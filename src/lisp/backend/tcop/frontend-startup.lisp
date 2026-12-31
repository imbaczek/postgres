;;;; Handle startup, cancellation, connection admission and authentication.

(in-package #:pg)

(defun process-cancel-request (body)
  "Cancel the named backend only when its PID and secret key both match."
  (let* ((pid (bytes-to-u32 body 4))
         (key (bytes-to-u32 body 8))
         (backend (lookup-backend pid)))
    (when (and backend
               (integerp (backend-cancel-key backend))
               (cancel-key-matches-p key (backend-cancel-key backend)))
      (cancel-backend backend)))
  (values))

(defun parse-startup-params (body)
  (let ((params '())
        (i 4))
    (loop
      (when (>= i (length body))
        (ereport-fatal "08P01" "startup packet is missing its parameter terminator"))
      (when (zerop (aref body i))
        (unless (= i (1- (length body)))
          (ereport-fatal "08P01" "startup packet has bytes after its terminator"))
        (return))
      (multiple-value-bind (key next) (read-wire-cstring body i :errorp nil)
        (unless key
          (ereport-fatal "08P01" "startup packet contains an unterminated parameter name"))
        (multiple-value-bind (value next2) (read-wire-cstring body next :errorp nil)
          (unless value
            (ereport-fatal "08P01" "startup packet contains an unterminated parameter value"))
          (push (cons key value) params)
          (setf i next2))))
    (nreverse params)))

(defun read-startup-until-ready (stream &optional before-startup)
  "Consume SSL/GSS requests; return StartupMessage or NIL for a CancelRequest.

BEFORE-STARTUP runs after the request code is known to be something other than
CancelRequest, before the rest of that packet is read."
  (loop
    (multiple-value-bind (body cancel-request-p)
        (read-startup-packet stream
                             :before-body before-startup
                             :bypass-code +cancel-request-code+)
      (when (null body)
        (return-from read-startup-until-ready nil))
      ;; CancelRequest has no session state to register or modify. Its narrow
      ;; handler can run during transaction drain, and ASDF deferral captures
      ;; only a query that was already active when the request arrived.
      (when cancel-request-p
        (unless (= (length body) 12)
          (with-live-operation
            (ereport-fatal "08P01" "cancel request packet has an invalid length")))
        ;; This handler calls reloadable backend lookup and cancellation code.
        ;; Count it during drain; during ASDF, retain only a matching active
        ;; query token so an idle request cannot affect the backend's next query.
        (with-live-operation-cancel-request (body)
          (when *backend*
            (unregister-backend *backend*))
          (process-cancel-request body))
        (return-from read-startup-until-ready nil))
      ;; Packet reads stay outside the gate; validation and ordinary startup
      ;; processing are short and must not overlap live function redefinition.
      (with-live-operation
        (when (< (length body) 4)
          (ereport-fatal "08P01" "startup packet is missing its request code"))
        (let ((code (bytes-to-u32 body 0)))
          (cond
            ((= code +ssl-request-code+)
             (unless (= (length body) 4)
               (ereport-fatal "08P01" "SSL request packet has an invalid length"))
             (write-byte (char-code #\N) stream)
             (force-output stream))
            ((= code +gssenc-request-code+)
             (unless (= (length body) 4)
               (ereport-fatal "08P01" "GSS encryption request packet has an invalid length"))
             (write-byte (char-code #\N) stream)
             (force-output stream))
            (t
             (return-from read-startup-until-ready body))))))))

(defun startup-replication-mode (value)
  (cond
    ((null value) nil)
    ((string= value "database") :database)
    (t
     (handler-case
         (when (startup-parse-boolean-setting value) :physical)
       (error ()
         (ereport-fatal "22023" "invalid value for parameter \"replication\": \"~a\"" value
                        :hint "Valid values are: \"false\", 0, \"true\", 1, \"database\"."))))))

(defun startup-replication-parameters-mode (params)
  "Resolve repeated replication parameters using their startup packet order.
An enabled database mode stays selected if a later enabled value is physical."
  (let ((enabled nil) (database-p nil))
    (dolist (pair params)
      (when (string= "replication" (car pair))
        (let ((mode (startup-replication-mode (cdr pair))))
          (setf enabled (not (null mode)))
          (when (eq mode :database) (setf database-p t)))))
    (when enabled (if database-p :database :physical))))

(defvar *hot-standby-reported-backends* (make-hash-table :test #'eq :weakness :key))

(defvar *hot-standby-report-lock* (sb-thread:make-mutex :name "hot standby status reports"))

(defun report-hot-standby-status (stream &optional initial)
  "Report startup recovery status and its later change to off on this connection.
Call under admission, before query execution. Remember only connections that
were told on, using weak keys so disconnected backends are not retained. Send
outside the report lock; a blocked client must not hold up other reports.
Like C ReportChangedGUCOptions, recovery can only change from on to off."
  (let* ((standby (recovery-in-progress-p))
         (report (sb-thread:with-mutex (*hot-standby-report-lock*)
                   (prog1 (or initial
                              (and (not standby)
                                   (gethash *backend* *hot-standby-reported-backends*)))
                     (if standby
                         (when initial (setf (gethash *backend* *hot-standby-reported-backends*) t))
                         (remhash *backend* *hot-standby-reported-backends*))))))
    (when report (send-parameter-status stream "in_hot_standby" (if standby "on" "off")))))

(defun admit-startup-backend-with-configuration (backend configuration peer &optional peer-port)
  (postmaster-admit-startup-backend
   backend (startup-configuration-max-connections configuration)
   (startup-configuration-max-senders configuration) peer peer-port))

(defun authorize-and-admit-startup-backend (backend configuration user database peer &optional peer-port)
  "Admit a trusted startup or return :SCRAM before claiming any quota."
  (if (eq :scram (authentication-authorize (startup-configuration-authentication configuration)
                                           user database peer (backend-replication-mode backend)))
      :scram
      (progn
        (authentication-check-role-admission user (backend-replication-mode backend) database)
        (admit-startup-backend-with-configuration backend configuration peer peer-port))))

(defun startup-database (name)
  "Resolve the startup database, serializing creation with other catalog writers."
  (or (with-catalog-lock
        (gethash name (catalog-databases *catalog*)))
      (with-write-catalog-locks
        ;; Another backend may have created it while we waited for the write lock.
        (or (gethash name (catalog-databases *catalog*))
            (progn
              (when (or (recovery-in-progress-p) (rewind-restricted-sql-session-p))
                (ereport-fatal "3D000" "database ~s does not exist" name))
              (call-with-catalog-durability-rollback-under-lock
               (lambda () (remhash name (catalog-databases *catalog*)))
               (lambda ()
                 (prog1 (get-database name)
                   (save-catalog)))))))))

(defun finish-startup (stream params dbname)
  "Send startup parameters for an admitted backend."
  (send-auth-ok stream)
  (session-apply-startup-options params)
  (unless (eq (backend-replication-mode *backend*) :physical)
    (setf (backend-database-oid *backend*) (database-oid (startup-database dbname))))
  (send-parameter-status stream "server_version" *server-version*)
  (session-report-parameter stream "search_path" (session-search-path))
  (send-parameter-status stream "server_version_num" (princ-to-string *server-version-num*))
  (send-parameter-status stream "server_encoding" "UTF8")
  (send-parameter-status stream "client_encoding" "UTF8")
  (session-report-parameter stream "DateStyle" (session-extra-setting-value "datestyle"))
  (session-report-parameter stream "TimeZone" (or (gethash "timezone" (backend-settings *backend*)) "UTC"))
  (send-parameter-status stream "integer_datetimes" "on")
  (send-parameter-status stream "standard_conforming_strings" "on")
  (send-parameter-status stream "IntervalStyle" "postgres")
  (let ((user (backend-startup-user *backend*)))
    (let ((role (authentication-committed-role user)))
      (send-parameter-status stream "is_superuser" (if (or (null role) (pg-role-superuser-p role)) "on" "off"))
      (send-parameter-status stream "session_authorization" (if role user (current-user-name)))))
  (session-report-parameter stream "application_name" (session-publish-application-name))
  (send-parameter-status stream "default_transaction_read_only" "off")
  (report-hot-standby-status stream t)
  (let ((key (random-cancel-key)))
    (setf (backend-cancel-key *backend*) key)
    (send-backend-key-data stream (backend-pid *backend*) key))
  (finish-backend-activity-startup *backend*)
  (send-ready-for-query stream #\I))

(defun startup-authentication-timeout-seconds (configuration)
  (or (when configuration
        (startup-setting-value (startup-configuration-settings configuration)
                               "authentication_timeout"))
      60))

(defun process-startup (stream body)
  "Check startup and select HBA under admission.
Trust reserves quota immediately. SCRAM releases admission for the network
exchange, then rechecks the configuration before reserving quota.
Capture the replication source identity for later sender registration."
  (multiple-value-bind (configuration params user dbname peer peer-port)
      (with-live-operation
        (let* ((configuration (startup-require-configuration))
               (code (bytes-to-u32 body 0))
               (major (ash code -16)))
          (unless (= major 3)
            (ereport "0A000"
                     (format nil "unsupported frontend protocol ~a.~a" major (logand code #xFFFF))))
          (unless (conns-allowed-p)
            (ereport-fatal "57P03" "the database system is shutting down"))
          (let* ((params (parse-startup-params body))
                 (replication (startup-replication-parameters-mode params))
                 (app (or (startup-last-parameter params "application_name") "")))
            (multiple-value-bind (user dbname) (authentication-startup-identities params replication)
              (setf (backend-startup-user *backend*) user
                    (backend-database *backend*) dbname
                    (backend-application-name *backend*) app
                    (backend-replication-mode *backend*) replication
                    (backend-replication-source-id *backend*)
                    (when replication (nth-value 0 (sync-replication-configuration-state))))
              (when (and (recovery-in-progress-p) (not (startup-configuration-hot-standby configuration)))
                (ereport-fatal "57P03" "the database system is not accepting connections"
                               :detail "Hot standby mode is disabled."))
              (multiple-value-bind (peer peer-port) (sb-bsd-sockets:socket-peername (backend-socket *backend*))
                (unless (eq :scram (authorize-and-admit-startup-backend
                                    *backend* configuration user dbname peer peer-port))
                  (return-from process-startup (finish-startup stream params dbname)))
                (values configuration params user dbname peer peer-port))))))
    (handler-case
        (authenticate-role-scram stream user (startup-authentication-timeout-seconds configuration))
      (sb-ext:timeout ()
        ;; Like PostgreSQL's authentication interrupt, close without a wire error.
        (return-from process-startup :authentication-timeout)))
    (with-live-operation
      (unless (and (conns-allowed-p) (eq configuration (startup-require-configuration)))
        (ereport-fatal "57P03" "startup configuration changed; retry the connection"))
      (authentication-check-role-admission user (backend-replication-mode *backend*) dbname)
      (admit-startup-backend-with-configuration *backend* configuration peer peer-port)
      (setf (backend-authenticated-system-user *backend*)
            (concatenate 'string "scram-sha-256:" user))
      (finish-startup stream params dbname))))
