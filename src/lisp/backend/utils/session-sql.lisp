;;;; SQL setting lookup and assignment under the session's transaction stack.

(in-package #:pg)

(defun valid-timezone-value-p (value)
  (and (sql-timezone-name-valid-p value)
       (handler-case (progn (sql-load-timezone value) t)
         (error () nil))))

(defun session-set-timezone (value &optional local-p (assign-p t))
  "Validate a timezone and apply it through the transaction setting stack."
  (let ((reset-p (or (eq value :default) (eq value +null+))))
    (unless (or reset-p (valid-timezone-value-p value))
      (ereport "22023" "invalid value for parameter \"TimeZone\": \"~a\"" value))
    (when assign-p
      (session-assign-setting-binding "timezone" value reset-p local-p))
    (gethash "timezone" (backend-settings *backend*) "UTC")))

(defun set-session-search-path (value &optional local-p)
  "Validate and save the search path and report changes at the next boundary."
  (let* ((reset-p (or (eq value +null+) (eq value :default)))
         (text (unless reset-p value)))
    (when text (parse-sql-search-path text))
    (session-assign-setting-binding "search_path" text reset-p local-p)
    (session-search-path)))

(defun session-set-scoped-value (name value local-p &key validate-only)
  "Handle a setting that supports both session and transaction scope.
SET LOCAL outside a transaction still validates the value and emits any
truncation notice. It must leave the settings stack untouched."
  (when (and validate-only (or (eq value :default) (eq value +null+)))
    (return-from session-set-scoped-value))
  (cond
    ((string= name "application_name")
     (if validate-only (session-application-name-value value) (session-set-application-name value local-p)))
    ((string= name "search_path")
     (if validate-only (parse-sql-search-path value) (set-session-search-path value local-p)))
    ((string= name "timezone")
     (session-set-timezone value local-p (not validate-only)))
    ((string= name "synchronous_commit")
     (if validate-only (session-normalize-synchronous-commit value)
         (session-set-synchronous-commit value local-p)))
    (t
     (if validate-only (session-normalize-extra-setting name value)
         (session-assign-descriptor-setting name value local-p)))))

(defun session-set-extra-setting (name value)
  "Set or reset a session setting, saving the transaction's settings before changes.
The saved settings allow an abort to restore the values in effect at transaction start."
  (when (member name *session-local-setting-names* :test #'string=)
    (return-from session-set-extra-setting (session-set-scoped-value name value nil)))
  (when (and *statement-statistics-store*
             (member name '("pg_stat_statements.track" "pg_stat_statements.track_planning")
                     :test #'string=))
    (let* ((user (backend-startup-user *backend*))
           (role (and user (authentication-committed-role user))))
      (unless (if role (pg-role-superuser-p role) (equal user "postgres"))
        (ereport "42501" "permission denied to set parameter ~s" name))))
  (let* ((settings (backend-settings *backend*))
         (reset-p (or (eq value :default) (eq value +null+)))
         (reset (backend-settings-reset *backend*)))
    (session-remember-settings)
    (when (and (not (find-session-setting name)) (session-custom-setting-p name))
      (unless (nth-value 1 (gethash name reset))
        (setf (gethash name reset) "")))
    (if reset-p
        (multiple-value-bind (baseline present-p) (gethash name reset)
          (if present-p (setf (gethash name settings) baseline) (remhash name settings))
          (if (gethash (list :source name) reset)
              (setf (gethash (list :source name) settings) (gethash (list :source name) reset))
              (remhash (list :source name) settings)))
        (progn
          (setf (gethash name settings)
                (session-normalize-extra-setting name value)
                (gethash (list :source name) settings) "session")))
    (session-extra-setting-value name)))

(defun set-config-value (name value local-p)
  "Set a supported session binding and return its effective display value."
  (when (and *backend* (backend-savepoints *backend*)
             (not (and (stringp name) (member name *session-local-setting-names* :test #'string-equal))))
    (ereport "0A000" "set_config is not supported with an active savepoint"))
  (when (eq name +null+)
    (ereport "22004" "SET requires parameter name"))
  (let ((setting (string-downcase name))
        (local-p (and local-p (not (eq local-p +null+)))))
    (startup-check-session-setting setting)
    (cond
      ((member setting *session-local-setting-names* :test #'string=)
       (session-set-scoped-value setting value local-p)
       (sql-setting-value setting))
      ((session-extra-setting-p setting)
       (when local-p
         (ereport "0A000" "transaction-local settings are not supported"))
       (session-set-extra-setting setting value))
      (t (ereport "42704" "unrecognized configuration parameter \"~a\"" name)))))

(defun sql-setting-value (name &optional missing-ok (configuration nil configuration-p))
  "Render the effective display value, using a supplied startup snapshot for a bulk read."
  (setf name (string-downcase name))
  (when (string= name "effective_wal_level")
    (return-from sql-setting-value
      (if configuration-p (startup-effective-wal-level configuration) (startup-effective-wal-level))))
  (multiple-value-bind (value present-p)
      (if configuration-p
          (session-extra-setting-value name configuration)
          (session-extra-setting-value name))
    (when present-p (return-from sql-setting-value value)))
  (multiple-value-bind (value present-p)
      (if configuration-p
          (startup-setting-show-value name configuration)
          (startup-setting-show-value name))
    (when present-p (return-from sql-setting-value value)))
  (cond
    ((string= name "transaction_isolation")
     (ecase (backend-isolation-level *backend*)
       (:read-committed "read committed") (:repeatable-read "repeatable read")))
    ((string= name "transaction_read_only")
     (if (backend-transaction-read-only-p) "on" "off"))
    ((string= name "in_hot_standby") (if (recovery-in-progress-p) "on" "off"))
    ((string= name "default_transaction_read_only") "off")
    ((string= name "wal_segment_size") (startup-format-unit +wal-segment-size+ :bytes))
    ((string= name "data_directory_mode")
     (format nil "~4,'0o" (logand #o777 (sb-posix:stat-mode (sb-posix:stat (namestring *pgdata*))))))
    ((string= name "server_version") *server-version*)
    ((string= name "server_version_num") (princ-to-string *server-version-num*))
    ((string= name "search_path") (session-search-path))
    ((member name '("client_encoding" "server_encoding") :test #'string=) "UTF8")
    ((string= name "timezone") (or (gethash "timezone" (backend-settings *backend*)) "UTC"))
    ((string= name "datestyle") "ISO, MDY")
    ((string= name "standard_conforming_strings") "on")
    ((string= name "is_superuser") "on")
    (missing-ok +null+)
    (t (ereport "42704" "unrecognized configuration parameter ~s" name))))
