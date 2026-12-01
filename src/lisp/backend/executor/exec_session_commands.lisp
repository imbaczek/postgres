;;;; exec_session_commands.lisp -- Transaction commands and session settings.

(in-package #:pg)

(defun note-query-error ()
  "Record that the current statement failed, matching PostgreSQL.

An error inside an explicit transaction block moves it to the aborted
state even when it happens while parsing, before EXECUTE-STATEMENT has
run, so the next command reports 25P02.  An implicit transaction is
rolled back immediately."
  (when *backend*
    (when (eq (backend-state *backend*) :in-progress)
      (if (backend-explicit *backend*)
          (abort-transaction-block)
          (abort-transaction)))
    (wal-cleanup-backend-physical-slots *backend*)))

;;; ---- transaction commands ----

(defun copy-session-settings (settings)
  (let ((copy (make-hash-table :test (hash-table-test settings))))
    (maphash (lambda (key value) (setf (gethash key copy) value)) settings)
    copy))

(defun restore-session-settings (stream)
  "Restore the saved settings table after abort and republish the activity value.
Do not perform wire I/O while restoring transaction state."
  (declare (ignore stream))
  (sb-sys:without-interrupts
    (let ((settings (backend-settings-transaction-start *backend*)))
      (when settings
        (setf (backend-settings *backend*) settings
              (backend-settings-transaction-start *backend*) nil)
        (session-publish-application-name)))))

(declaim (ftype function exec-set-transaction))

(defun command-begin (stream ast)
  (when (and (member :read-only ast) (not (getf ast :read-only)))
    (recovery-check-read-write))
  (when (and (eq (backend-state *backend*) :in-progress)
             (backend-implicit-query-block *backend*)
             (not (backend-explicit *backend*)))
    (setf (backend-explicit *backend*) t
          (backend-implicit-query-block *backend*) nil)
    (exec-set-transaction ast)
    (send-command-complete stream "BEGIN")
    (return-from command-begin))
  (if (eq (backend-state *backend*) :idle)
      (progn
        (clear-backend-command-id-used *backend*)
        (setf (backend-explicit *backend*) t
              (backend-isolation-level *backend*)
              (or (getf ast :isolation-level) :read-committed)
              (backend-read-only *backend*) (or (recovery-in-progress-p) (getf ast :read-only))
              (backend-command-id *backend*) 0
              (backend-xid *backend*) nil
              (backend-snapshot *backend*) nil
              (backend-transaction-snapshot *backend*) nil
              (backend-transaction-snapshot-registration *backend*) nil
              (backend-first-snapshot-set *backend*) nil
              (backend-dirty-relations *backend*) '()
              (backend-settings-transaction-start *backend*)
              (copy-session-settings (backend-settings *backend*)))
        (set-backend-state *backend* :in-progress))
      (send-notice stream "there is already a transaction in progress"))
  (send-command-complete stream "BEGIN"))

(defun command-commit (stream)
  (case (backend-state *backend*)
    (:aborted
     (abort-transaction)
     (restore-session-settings stream)
     (send-command-complete stream "ROLLBACK"))
    (:in-progress
     (commit-transaction)
     ;; Commit record and target progress are durable before the worker can
     ;; acknowledge the publisher, as logical/worker.c expects.
     (when (string= (or (backend-application-name *backend*) "")
                    "pg-lisp-subscribe-apply")
       (logical-test-failpoint :after-target-commit-before-command-response))
     (send-command-complete stream "COMMIT"))
    (t
     (send-notice stream "there is no transaction in progress")
     (send-command-complete stream "COMMIT"))))

(defun command-rollback (stream)
  (if (eq (backend-state *backend*) :idle)
      (progn
        (send-notice stream "there is no transaction in progress")
        (send-command-complete stream "ROLLBACK"))
      (progn
        (abort-transaction)
        (restore-session-settings stream)
        (send-command-complete stream "ROLLBACK"))))

(defun command-checkpoint (stream)
  (if (recovery-in-progress-p)
      (physical-recovery-checkpoint)
      (wal-checkpoint))
  (send-command-complete stream "CHECKPOINT"))

;;; ---- SET / SHOW / RESET ----

(defun known-show-setting-p (name)
  (member name '("transaction_isolation" "server_version"
                 "server_version_num" "client_encoding" "server_encoding"
                 "timezone" "datestyle" "standard_conforming_strings"
                 "is_superuser" "search_path")
          :test #'string=))

(defun valid-timezone-value-p (value)
  (and (sql-timezone-name-valid-p value)
       (handler-case (progn (sql-load-timezone value) t)
         (error () nil))))

(defun transaction-isolation-setting-value (value)
  (cond
    ((and (stringp value) (string-equal value "read committed"))
     :read-committed)
    ((and (stringp value) (string-equal value "repeatable read"))
     :repeatable-read)
    ((and (stringp value) (string-equal value "serializable"))
     (ereport "0A000" "serializable is not supported"))
    ((and (stringp value) (string-equal value "read uncommitted"))
     (ereport "0A000" "read uncommitted is not supported"))
    (t
     (ereport "22023" "invalid value for parameter \"transaction_isolation\": ~s"
              value))))

(defvar *executing-do-p* nil)

(defun exec-set (stream ast)
  (let* ((name (or (and (getf ast :name)
                        (string-downcase (getf ast :name)))
                   ""))
         (raw-value (getf ast :value))
         (value (if (eq raw-value :default)
                    (cond
                      ((string= name "timezone") "UTC")
                      ((string= name "transaction_isolation") "read committed")
                      ((string= name "client_encoding") "UTF8")
                      ((string= name "standard_conforming_strings") "on")
                      (t :default))
                    raw-value)))
    (when (and (eq raw-value :default) (not (session-extra-setting-p name))
               (nth-value 1 (gethash name (backend-settings-reset *backend*))))
      (setf raw-value (gethash name (backend-settings-reset *backend*)) value raw-value))
    (startup-check-session-setting name)
    (cond
      ((and (member name *session-local-setting-names* :test #'string=)
            (getf ast :local-p))
       (if (or *executing-do-p* (backend-explicit *backend*) (backend-implicit-query-block *backend*))
           (cond ((string= name "application_name") (session-set-application-name raw-value t))
                 ((string= name "work_mem") (session-set-work-memory raw-value t))
                 (t (session-set-synchronous-commit raw-value t)))
           (progn
             (send-notice stream "SET LOCAL can only be used in transaction blocks" "WARNING" "25P01")
             (unless (or (eq raw-value :default) (eq raw-value +null+))
               (cond ((string= name "application_name") (session-application-name-value raw-value))
                     ((string= name "work_mem") (session-normalize-extra-setting name raw-value))
                     (t (session-normalize-synchronous-commit raw-value)))))))
      ((session-extra-setting-p name) (session-set-extra-setting name raw-value))
      ((string= name "search_path")
       (set-session-search-path (if (eq raw-value :default) +null+ value)))
      ((getf ast :transaction-options-p)
       (exec-set-transaction (getf ast :transaction-options)))
      ;; Session characteristics set defaults for future transactions. This
      ;; server's only supported default is READ COMMITTED, so accepting it is
      ;; a no-op even when the current transaction uses REPEATABLE READ.
      ((getf ast :session-characteristics-p)
       (values))
      ((string= name "timezone")
       (if (eq raw-value :default)
           (remhash "timezone" (backend-settings *backend*))
           (progn
             (when (string-equal value "local")
               (ereport "0A000" "this TIME ZONE value is not supported"))
             (unless (valid-timezone-value-p value)
               (ereport "22023"
                        "invalid value for parameter \"TimeZone\": \"~a\""
                        value))
             (setf (gethash "timezone" (backend-settings *backend*)) value)))
       )
      ((string= name "transaction_isolation")
       (let ((isolation-level (transaction-isolation-setting-value value)))
         (if (and (or *executing-do-p* (backend-explicit *backend*))
                  (eq (backend-state *backend*) :in-progress))
             (exec-set-transaction (list :isolation-level isolation-level))
             (unless (eq isolation-level :read-committed)
               (ereport "0A000"
                        "session transaction isolation defaults are not supported")))))
      ((string= name "client_encoding")
       (unless (string-equal value "UTF8")
         (ereport "0A000" "only UTF8 client encoding is supported")))
      ((string= name "standard_conforming_strings")
       (unless (string-equal value "on")
         (ereport "0A000" "standard_conforming_strings can only be on")))
      ((known-show-setting-p name)
       (ereport "0A000" "configuration parameter \"~a\" is read-only"
                name))
      (t
       (ereport "42704" "unrecognized configuration parameter \"~a\""
                name)))
    (send-command-complete stream "SET")))

(defun exec-set-transaction-snapshot (stream ast)
  (import-exported-logical-snapshot (getf ast :token))
  (send-command-complete stream "SET"))

(defun exec-set-transaction (characteristics)
  (let* ((backend *backend*)
         (isolation-specified-p (member :isolation-level characteristics))
         (new-isolation (getf characteristics :isolation-level))
         (read-mode-specified-p (member :read-only characteristics))
         (new-read-only (getf characteristics :read-only)))
    (unless (and (or *executing-do-p* (backend-explicit backend))
                 (eq (backend-state backend) :in-progress))
      (ereport "25001" "SET TRANSACTION can only be used in transaction blocks"))
    ;; PostgreSQL permits idempotent isolation changes after the first query.
    ;; A real isolation change must happen before the transaction snapshot.
    (when (and isolation-specified-p
               (not (eq new-isolation (backend-isolation-level backend)))
               (backend-first-snapshot-set backend))
      (ereport "25001"
               "SET TRANSACTION ISOLATION LEVEL must be called before any query"))
    ;; Like PostgreSQL's transaction_read_only GUC, READ WRITE cannot be
    ;; enabled in a read-only transaction after its first snapshot. Switching
    ;; a read-write transaction to read-only remains legal after reads.
    (when (and read-mode-specified-p
               (backend-read-only backend)
               (not new-read-only)
               (backend-first-snapshot-set backend))
      (ereport "25001"
               "transaction read-write mode must be set before any query"))
    (when (and read-mode-specified-p (not new-read-only))
      (recovery-check-read-write))
    (when isolation-specified-p
      (setf (backend-isolation-level backend)
            new-isolation))
    (when read-mode-specified-p
      (setf (backend-read-only backend)
            new-read-only)))
  (values))

(defun exec-reset (stream ast)
  (let ((name (string-downcase (getf ast :name))))
    (startup-check-session-setting name)
    (cond
      ((session-extra-setting-p name) (session-set-extra-setting name :default))
      ((string= name "search_path")
       (set-session-search-path (gethash name (backend-settings-reset *backend*) +null+)))
      ((string= name "all")
       (set-session-search-path +null+)
       (session-reset-all-settings)
       )
      ((string= name "timezone")
       (let ((baseline (gethash "timezone" (backend-settings-reset *backend*))))
         (if baseline (setf (gethash "timezone" (backend-settings *backend*)) baseline)
             (remhash "timezone" (backend-settings *backend*))))
       )
      ((member name '("transaction_isolation" "client_encoding"
                      "standard_conforming_strings")
               :test #'string=)
       ;; These settings have a fixed supported value in this server.
       (values))
      ((known-show-setting-p name)
       (ereport "0A000" "configuration parameter \"~a\" cannot be reset"
                name))
      (t
       (ereport "42704" "unrecognized configuration parameter \"~a\""
                name)))
    (send-command-complete stream "RESET")))

(defun sql-setting-value (name &optional missing-ok)
  "Shared SHOW/current_setting value path, using C's human unit formatting."
  (setf name (string-downcase name))
  (when (string= name "effective_wal_level")
    (return-from sql-setting-value (startup-effective-wal-level)))
  (multiple-value-bind (value present-p) (session-extra-setting-value name)
    (when present-p (return-from sql-setting-value value)))
  (multiple-value-bind (value present-p) (startup-setting-show-value name)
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

(defun exec-show (stream ast)
  (let* ((name (string-downcase (getf ast :name)))
         (value (sql-setting-value name)))
    (send-row-description
     stream (list (make-result-column :name name :type-oid +textoid+
                                      :typlen -1 :typmod -1)))
    (send-data-row-text stream (list value))
    (send-command-complete stream "SHOW")))

;;; ---- DDL ----
