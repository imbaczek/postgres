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
        (setf (backend-reported-setting-specs *backend*) nil
              (backend-settings *backend*) settings
              (backend-settings-transaction-start *backend*) nil)
        (session-publish-application-name)))))

(declaim (ftype function exec-set-transaction))

(defun command-begin (stream ast)
  (when (and (member :read-only ast) (not (getf ast :read-only)))
    (recovery-check-read-write))
  ;; Promoting the implicit block must preserve settings undo for earlier statements.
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
        (with-write-lock (synchronize-relation-name-cache-generation))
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
              (backend-settings-transaction-start *backend*) nil)
        (set-backend-state *backend* :in-progress))
      (send-notice stream "there is already a transaction in progress"))
  (send-command-complete stream "BEGIN"))

(defun command-commit (stream)
  (when (or (eq (backend-state *backend*) :idle)
            (backend-implicit-query-block *backend*))
    (send-notice stream "there is no transaction in progress" "WARNING" "25P01"))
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
     (send-command-complete stream "COMMIT"))))

(defun command-rollback (stream)
  (when (or (eq (backend-state *backend*) :idle)
            (backend-implicit-query-block *backend*))
    (send-notice stream "there is no transaction in progress" "WARNING" "25P01"))
  (unless (eq (backend-state *backend*) :idle)
    (abort-transaction)
    (restore-session-settings stream))
  (send-command-complete stream "ROLLBACK"))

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

(defun session-set-timezone (value &optional local-p (assign-p t))
  "Validate a timezone and apply it through the transaction setting stack."
  (let ((reset-p (or (eq value :default) (eq value +null+))))
    (unless (or reset-p (valid-timezone-value-p value))
      (ereport "22023" "invalid value for parameter \"TimeZone\": \"~a\"" value))
    (when assign-p
      (session-assign-setting-binding "timezone" value reset-p local-p))
    (gethash "timezone" (backend-settings *backend*) "UTC")))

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
    (when (and (eq raw-value :default) (not (string= name "timezone"))
               (not (session-extra-setting-p name))
               (nth-value 1 (gethash name (backend-settings-reset *backend*))))
      (setf raw-value (gethash name (backend-settings-reset *backend*)) value raw-value))
    (startup-check-session-setting name)
    (cond
      ((and (member name *session-local-setting-names* :test #'string=)
            (getf ast :local-p))
       (if (or *executing-do-p* (backend-explicit *backend*) (backend-implicit-query-block *backend*))
           (cond ((string= name "application_name") (session-set-application-name raw-value t))
                 ((string= name "search_path") (set-session-search-path raw-value t))
                 ((string= name "timezone") (session-set-timezone raw-value t))
                 ((member name *session-local-descriptor-names* :test #'string=)
                  (session-assign-descriptor-setting name raw-value t))
                 (t (session-set-synchronous-commit raw-value t)))
           (progn
             (send-notice stream "SET LOCAL can only be used in transaction blocks" "WARNING" "25P01")
             (unless (or (eq raw-value :default) (eq raw-value +null+))
               (cond ((string= name "application_name") (session-application-name-value raw-value))
                     ((string= name "search_path") (parse-sql-search-path raw-value))
                     ((string= name "timezone") (session-set-timezone raw-value nil nil))
                     ((member name *session-local-descriptor-names* :test #'string=)
                      (session-normalize-extra-setting name raw-value))
                     (t (session-normalize-synchronous-commit raw-value)))))))
      ((session-extra-setting-p name) (session-set-extra-setting name raw-value))
      ((string= name "search_path")
       (set-session-search-path (if (eq raw-value :default) +null+ value)))
      ((getf ast :transaction-options-p)
       (let ((options (getf ast :transaction-options)))
         (if (eq (backend-state *backend*) :idle)
             (progn
               (send-notice stream "SET TRANSACTION can only be used in transaction blocks"
                            "WARNING" "25P01")
               (when (and (member :read-only options) (not (getf options :read-only)))
                 (recovery-check-read-write)))
             (exec-set-transaction options))))
      ;; Session characteristics set defaults for future transactions. This
      ;; server's only supported default is READ COMMITTED, so accepting it is
      ;; a no-op even when the current transaction uses REPEATABLE READ.
      ((getf ast :session-characteristics-p)
       (values))
      ((string= name "timezone") (session-set-timezone raw-value))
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
    (unless (and (or *plpgsql-execution-p* (backend-explicit backend)
                     (backend-implicit-query-block backend))
                 (eq (backend-state backend) :in-progress))
      (ereport "25001" "SET TRANSACTION can only be used in transaction blocks"))
    ;; PostgreSQL permits idempotent isolation changes after the first query.
    ;; A real isolation change must happen before the transaction snapshot.
    (when (and isolation-specified-p (not (eq new-isolation (backend-isolation-level backend))))
      (cond ((backend-first-snapshot-set backend)
             (ereport "25001" "SET TRANSACTION ISOLATION LEVEL must be called before any query"))
            ((backend-savepoints backend)
             (ereport "25001" "SET TRANSACTION ISOLATION LEVEL must not be called in a subtransaction"))))
    ;; Like PostgreSQL's transaction_read_only GUC, READ WRITE cannot be
    ;; enabled in a read-only transaction after its first snapshot. Switching
    ;; a read-write transaction to read-only remains legal after reads.
    (when (and read-mode-specified-p (backend-read-only backend) (not new-read-only))
      (cond ((backend-savepoints backend)
             (ereport "25001" "cannot set transaction read-write mode inside a read-only transaction"))
            ((backend-first-snapshot-set backend)
             (ereport "25001" "transaction read-write mode must be set before any query"))))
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
      ((string= name "timezone") (session-set-timezone :default))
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

(defun show-result-column (name)
  "Describe a SHOW result using the canonical GUC spelling."
  (make-result-column
   :name (or (find name '("DateStyle" "IntervalStyle" "TimeZone") :test #'string-equal) name)
   :type-oid +textoid+ :typlen -1 :typmod -1))

(defparameter *show-all-setting-descriptions*
  '(("application_name" "Sets the application name to be reported in statistics and logs.")
    ("archive_command" "Sets the shell command that will be called to archive a WAL file.")
    ("archive_mode" "Allows archiving of WAL files using \"archive_command\".")
    ("authentication_timeout" "Sets the maximum allowed time to complete client authentication.")
    ("autovacuum" "Starts the autovacuum subprocess.")
    ("autovacuum_freeze_max_age"
     "Age at which to autovacuum a table to prevent transaction ID wraparound.")
    ("autovacuum_vacuum_insert_scale_factor"
     "Number of tuple inserts prior to vacuum as a fraction of reltuples.")
    ("autovacuum_vacuum_insert_threshold" "Minimum number of tuple inserts prior to vacuum.")
    ("autovacuum_vacuum_max_threshold"
     "Maximum number of tuple updates or deletes prior to vacuum.")
    ("autovacuum_analyze_scale_factor"
     "Number of tuple inserts, updates, or deletes prior to analyze as a fraction of reltuples.")
    ("autovacuum_analyze_threshold" "Minimum number of tuple inserts, updates, or deletes prior to analyze.")
    ("autovacuum_vacuum_scale_factor"
     "Number of tuple updates or deletes prior to vacuum as a fraction of reltuples.")
    ("autovacuum_vacuum_threshold" "Minimum number of tuple updates or deletes prior to vacuum.")
    ("bytea_output" "Sets the output format for bytea.")
    ("check_function_bodies" "Check routine bodies during CREATE FUNCTION and CREATE PROCEDURE.")
    ("checkpoint_timeout" "Sets the maximum time between automatic WAL checkpoints.")
    ("client_encoding" "Sets the client's character set encoding.")
    ("cluster_name" "Sets the name of the cluster, which is included in the process title.")
    ("data_directory" "Sets the server's data directory." :restricted)
    ("data_directory_mode" "Shows the mode of the data directory.")
    ("DateStyle" "Sets the display format for date and time values.")
    ("deadlock_timeout" "Sets the time to wait on a lock before checking for deadlock.")
    ("default_transaction_read_only" "Sets the default read-only status of new transactions.")
    ("effective_wal_level" "Shows effective WAL level.")
    ("enable_indexonlyscan" "Enables the planner's use of index-only-scan plans.")
    ("enable_partition_pruning" "Enables plan-time and execution-time partition pruning.")
    ("extra_float_digits" "Sets the number of digits displayed for floating-point values.")
    ("full_page_writes" "Writes full pages to WAL when first modified after a checkpoint.")
    ("hba_file" "Sets the server's \"hba\" configuration file." :restricted)
    ("hot_standby" "Allows connections and queries during recovery.")
    ("hot_standby_feedback"
     "Allows feedback from a hot standby to the primary that will avoid query conflicts.")
    ("ident_file" "Sets the server's \"ident\" configuration file." :restricted)
    ("in_hot_standby" "Shows whether hot standby is currently active.")
    ("IntervalStyle" "Sets the display format for interval values.")
    ("listen_addresses" "Sets the host name or IP address(es) to listen to.")
    ("log_hostname" "Logs the host name in the connection logs.")
    ("log_min_duration_statement"
     "Sets the minimum execution time above which all statements will be logged.")
    ("log_min_error_statement"
     "Causes all statements generating error at or above this level to be logged.")
    ("log_statement" "Sets the type of statements logged.")
    ("max_connections" "Sets the maximum number of concurrent connections.")
    ("max_locks_per_transaction" "Sets the maximum number of locks per transaction.")
    ("max_prepared_transactions"
     "Sets the maximum number of simultaneously prepared transactions.")
    ("max_replication_slots"
     "Sets the maximum number of simultaneously defined replication slots.")
    ("max_slot_wal_keep_size"
     "Sets the maximum WAL size that can be reserved by replication slots.")
    ("max_wal_senders" "Sets the maximum number of simultaneously running WAL sender processes.")
    ("max_wal_size" "Sets the WAL size that triggers a checkpoint.")
    ("max_worker_processes" "Maximum number of concurrent worker processes.")
    ("pg_lisp.build_revision" "Shows the build revision of the pg-lisp server.")
    ("pg_stat_statements.enabled" "Enables statement statistics collection.")
    ("pg_stat_statements.max"
     "Sets the maximum number of statements tracked by pg_stat_statements.")
    ("pg_stat_statements.max_text_bytes" "Sets the statement text storage limit in bytes.")
    ("pg_stat_statements.track" "Selects which statements are tracked by pg_stat_statements.")
    ("pg_stat_statements.track_planning"
     "Selects whether planning duration is tracked by pg_stat_statements.")
    ("pg_trgm.similarity_threshold" "Sets the threshold used by the % operator.")
    ("port" "Sets the TCP port the server listens on.")
    ("primary_conninfo"
     "Sets the connection string to be used to connect to the sending server." :restricted)
    ("primary_slot_name" "Sets the name of the replication slot to use on the sending server.")
    ("recovery_target"
     "Set to \"immediate\" to end recovery as soon as a consistent state is reached.")
    ("recovery_target_lsn"
     "Sets the LSN of the write-ahead log location up to which recovery will proceed.")
    ("recovery_target_name" "Sets the named restore point up to which recovery will proceed.")
    ("recovery_target_time" "Sets the time stamp up to which recovery will proceed.")
    ("recovery_target_timeline" "Specifies the timeline to recover into.")
    ("recovery_target_xid" "Sets the transaction ID up to which recovery will proceed.")
    ("reserved_connections"
     "Sets the number of connection slots reserved for roles with privileges of pg_use_reserved_connections.")
    ("restore_command"
     "Sets the shell command that will be called to retrieve an archived WAL file.")
    ("search_path" "Sets the schema search order for names that are not schema-qualified.")
    ("server_encoding" "Shows the server (database) character set encoding.")
    ("server_version" "Shows the server version.")
    ("server_version_num" "Shows the server version as an integer.")
    ("standard_conforming_strings"
     "Nonstandard strings are no longer supported; this can only be true.")
    ("statement_timeout" "Sets the maximum allowed duration of any statement.")
    ("superuser_reserved_connections"
     "Sets the number of connection slots reserved for superusers.")
    ("synchronous_commit" "Sets the current transaction's synchronization level.")
    ("synchronous_standby_names"
     "Number of synchronous standbys and list of names of potential synchronous ones.")
    ("temp_file_limit" "Limits the total size of all temporary files used by each process.")
    ("TimeZone" "Sets the time zone for displaying and interpreting time stamps.")
    ("track_commit_timestamp" "Collects transaction commit time.")
    ("transaction_isolation" "Sets the current transaction's isolation level.")
    ("transaction_read_only" "Sets the current transaction's read-only status.")
    ("wal_keep_size" "Sets the size of WAL files held for standby servers.")
    ("wal_level" "Sets the level of information written to the WAL.")
    ("wal_log_hints"
     "Writes full pages to WAL when first modified after a checkpoint, even for a non-critical modification.")
    ("wal_receiver_status_interval"
     "Sets the maximum interval between WAL receiver status reports to the sending server.")
    ("wal_segment_size" "Shows the size of write ahead log segments.")
    ("wal_writer_delay" "Time between WAL flushes performed in the WAL writer.")
    ("wal_writer_flush_after" "Amount of WAL written out by WAL writer that triggers a flush.")
    ("work_mem" "Sets the maximum memory to be used for query workspaces."))
  "Display names, short descriptions and visibility flags for supported SQL settings.
The standard entries follow guc_parameters.dat, omitting GUC_NO_SHOW_ALL.")

(defun show-result-columns (name)
  (if (string-equal name "all")
      (mapcar #'show-result-column '("name" "setting" "description"))
      (list (show-result-column name))))

(defun show-result-rows (name)
  "Read effective display values, omitting settings unavailable on this server."
  (if (string-equal name "all")
      (let ((configuration (startup-capture-configuration))
            (read-all-p (sql-has-role "pg_read_all_settings" "USAGE")))
        (loop for (display-name description restricted-p) in *show-all-setting-descriptions*
              for value = (cond
                            ((and restricted-p (not read-all-p)) +null+)
                            ((and (null configuration) (null *physical-recovery-state*)
                                  (string= display-name "effective_wal_level")) +null+)
                            ((and (null configuration) (string= display-name "data_directory_mode")
                                  (not (and *pgdata* (probe-file *pgdata*)))) +null+)
                            (t (sql-setting-value display-name t configuration)))
              unless (eq value +null+)
                collect (list display-name value description)))
      (list (list (sql-setting-value name)))))

(defun exec-show (stream ast)
  (let* ((name (string-downcase (getf ast :name)))
         (rows (show-result-rows name)))
    (send-row-description stream (show-result-columns name))
    (dolist (row rows) (send-data-row-text stream row))
    (send-command-complete stream "SHOW")))

;;; ---- DDL ----
