;;;; Record native subscription progress and validate the resume contract.

(in-package #:pg)

(defparameter +subscription-progress-table+ "pg_lisp_subscription_progress")
(defparameter +subscription-config-table+ "pg_lisp_subscription_config")

(defun logical-progress-table-ddl ()
  (format nil "CREATE TABLE IF NOT EXISTS ~a (source_slot varchar PRIMARY KEY, source_lsn varchar, state varchar NOT NULL, snapshot_token varchar)"
          +subscription-progress-table+))

(defun logical-progress-insert-query (slot lsn state token)
  (format nil "INSERT INTO ~a (source_slot, source_lsn, state, snapshot_token) VALUES (~a, ~a, ~a, ~a)"
          +subscription-progress-table+
          (logical-sql-literal slot) (logical-sql-literal lsn)
          (logical-sql-literal state) (logical-sql-literal token)))

(defun logical-progress-delete-query (slot)
  (format nil "DELETE FROM ~a WHERE source_slot = ~a"
          +subscription-progress-table+ (logical-sql-literal slot)))

(defun logical-progress-select-query (slot)
  (format nil "SELECT source_lsn, state, snapshot_token FROM ~a WHERE source_slot = ~a"
          +subscription-progress-table+ (logical-sql-literal slot)))

(defun logical-subscription-config-ddl ()
  (format nil "CREATE TABLE IF NOT EXISTS ~a (source_slot varchar PRIMARY KEY, source_host varchar NOT NULL, source_port integer NOT NULL, source_database varchar NOT NULL, table_allowlist varchar NOT NULL)"
          +subscription-config-table+))

(defun logical-subscription-config-values (options)
  (list (logical-subscription-options-source-host options)
        (logical-subscription-options-source-port options)
        (logical-subscription-options-source-database options)
        (format nil "~{~a~^,~}~a"
                (sort (copy-list
                       (logical-subscription-options-tables options))
                      #'string<)
                (if (logical-subscription-binary-profile-p options)
                    "|binary-bytea-v1" ""))))

(defun logical-subscription-config-insert-query (slot options)
  (destructuring-bind (host port database allowlist)
      (logical-subscription-config-values options)
    (unless (logical-subscription-options-source-identity options)
      (error "publisher cluster identity was not loaded before saving subscription config"))
    (format nil "INSERT INTO ~a (source_slot, source_host, source_port, source_database, table_allowlist) VALUES (~a, ~a, ~a, ~a, ~a)"
            +subscription-config-table+
            (logical-sql-literal slot)
            (logical-sql-literal
             (format nil "~a|~a" host
                     (logical-subscription-options-source-identity options))) port
            (logical-sql-literal database) (logical-sql-literal allowlist))))

(defun logical-subscription-config-select-query (slot)
  (format nil "SELECT source_host, source_port, source_database, table_allowlist FROM ~a WHERE source_slot = ~a"
          +subscription-config-table+ (logical-sql-literal slot)))

(defun logical-replace-progress-row (client slot lsn state token)
  (logical-target-query client (logical-progress-delete-query slot))
  (logical-target-query client (logical-progress-insert-query slot lsn state token)))

(defun logical-persist-progress
    (client slot lsn state token &key before-commit after-commit)
  (logical-target-transaction
   client
   (lambda () (logical-replace-progress-row client slot lsn state token))
   :before-commit before-commit
   :after-commit after-commit))

(defun logical-persist-initial-progress (client options slot lsn state token)
  (logical-target-transaction
   client
   (lambda ()
     (logical-target-query
      client (logical-progress-delete-query slot))
     (logical-target-query client (logical-progress-insert-query slot lsn state token))
     (logical-target-query
      client (format nil "DELETE FROM ~a WHERE source_slot = ~a"
                     +subscription-config-table+ (logical-sql-literal slot)))
     (logical-target-query
      client (logical-subscription-config-insert-query slot options)))))

(defun logical-read-progress (client slot)
  (let ((rows (logical-target-query client (logical-progress-select-query slot))))
    (when rows
      (let ((row (first rows)))
        (list :lsn (aref row 0) :state (aref row 1) :token (aref row 2))))))

(defun logical-read-subscription-config (client slot)
  (let ((rows
          (logical-target-query
           client (logical-subscription-config-select-query slot))))
    (when rows
      (let ((row (first rows)))
        (let* ((stored-host (aref row 0))
               (separator (position #\| stored-host)))
          (list :source-host (if separator
                                 (subseq stored-host 0 separator)
                                 stored-host)
                :source-identity (and separator
                                      (subseq stored-host (1+ separator)))
                :source-port (parse-integer (aref row 1))
                :source-database (aref row 2)
                :table-allowlist (aref row 3)))))))

(defun logical-validate-resume-config
    (options progress config &optional (check-source-identity-p t))
  (when progress
    (unless config
      (error "saved subscriber source and table configuration is missing; recreate its target progress"))
    (destructuring-bind (host port database allowlist)
        (logical-subscription-config-values options)
      (unless (and (string= host (getf config :source-host))
                   (= port (getf config :source-port))
                   (string= database (getf config :source-database))
                   (string= allowlist (getf config :table-allowlist))
                   (or (not check-source-identity-p)
                       (equal
                        (logical-subscription-options-source-identity options)
                        (getf config :source-identity))))
        (error "subscriber source or table allowlist does not match saved progress"))))
  (values))

(defun logical-ensure-progress-table (client)
  (logical-target-query client (logical-progress-table-ddl))
  (logical-target-query client (logical-subscription-config-ddl)))
