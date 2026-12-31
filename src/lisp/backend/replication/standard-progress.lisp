;;;; Persist standard subscription intent, owned slots and durable progress.

(in-package #:pg)

(defparameter +standard-subscription-table+ "pg_lisp_standard_subscriptions")

(defun logical-standard-attempt-slot-p (name)
  (and (stringp name) (= (length name) 35) (string= name "pl_" :end1 3)
       (every (lambda (char) (find char "0123456789abcdef")) (subseq name 3))))

(defun logical-standard-ensure-state-table (target)
  (pg-client-query target
                   (format nil "CREATE TABLE IF NOT EXISTS ~a (subscription_key varchar PRIMARY KEY, source_host varchar NOT NULL, source_port integer NOT NULL, source_database varchar NOT NULL, source_identity varchar NOT NULL, publication_name varchar NOT NULL, table_allowlist varchar NOT NULL, output_plugin varchar NOT NULL, actual_slot varchar NOT NULL, state varchar NOT NULL, source_lsn varchar)"
                           +standard-subscription-table+)))

(defun logical-standard-config-values (options)
  (list (logical-subscription-options-source-host options)
        (write-to-string (logical-subscription-options-source-port options))
        (logical-subscription-options-source-database options)
        (logical-subscription-options-source-identity options)
        (logical-subscription-options-publication options)
        (format nil "~{~a~^,~}" (sort (copy-list (logical-subscription-options-tables options)) #'string<))
        "pgoutput"))

(defun logical-standard-read-state (target options)
  (let ((rows (pg-client-query
               target
               (format nil "SELECT source_host,source_port,source_database,source_identity,publication_name,table_allowlist,output_plugin,actual_slot,state,source_lsn FROM ~a WHERE subscription_key=~a"
                       +standard-subscription-table+
                       (logical-sql-literal (logical-subscription-options-slot-name options))))))
    (when rows
      (let ((row (first rows)))
        (list :config (subseq (coerce row 'list) 0 7)
              :actual-slot (aref row 7) :state (aref row 8) :lsn (aref row 9))))))

(defun logical-standard-validate-state (options state &optional (identity-p t))
  (when state
    (let ((wanted (logical-standard-config-values options))
          (saved (getf state :config)))
      (unless (and (= 7 (length saved))
                   (loop for value in wanted for old in saved for index from 0
                         always (or (and (not identity-p) (= index 3)) (equal value old))))
        (error "standard subscriber source/publication/table configuration changed"))
      (unless (logical-standard-attempt-slot-p (getf state :actual-slot))
        (error "standard subscriber has an invalid saved attempt slot")))))

(defun logical-standard-write-state (target options state lsn)
  (let ((slot (logical-subscription-options-slot-name options)))
    (pg-client-query target
                     (format nil "DELETE FROM ~a WHERE subscription_key=~a"
                             +standard-subscription-table+ (logical-sql-literal slot)))
    (pg-client-query target
                     (format nil "INSERT INTO ~a VALUES (~a)"
                             +standard-subscription-table+
                             (format nil "~{~a~^,~}"
                                     (mapcar #'logical-sql-literal
                                             (append (list slot) (logical-standard-config-values options)
                                                     (list (logical-subscription-options-actual-slot options) state lsn))))))))

(defun logical-standard-persist-state (target options state lsn &key before-commit after-commit)
  (logical-target-transaction
   target (lambda () (logical-standard-write-state target options state lsn))
   :before-commit before-commit :after-commit after-commit))

(defun logical-standard-save-lsn (target options lsn)
  ;; This UPDATE runs in the same target transaction as the applied row changes.
  (multiple-value-bind (rows columns tag)
      (pg-client-query target
                       (format nil "UPDATE ~a SET source_lsn=~a WHERE subscription_key=~a AND actual_slot=~a AND state='ready'"
                               +standard-subscription-table+ (logical-sql-literal lsn)
                               (logical-sql-literal (logical-subscription-options-slot-name options))
                               (logical-sql-literal (logical-subscription-options-actual-slot options))))
    (declare (ignore rows columns))
    (logical-assert-one-row-affected tag "standard progress update")))

(defun logical-standard-new-attempt-slot ()
  (let ((bytes (make-array 16 :element-type '(unsigned-byte 8))))
    (with-open-file (input #p"/dev/urandom" :element-type '(unsigned-byte 8))
      (unless (= 16 (read-sequence bytes input)) (error "could not read slot-name entropy")))
    (string-downcase (format nil "pl_~{~2,'0x~}" (coerce bytes 'list)))))

(defun logical-standard-remote-slot (source options)
  (let ((rows (pg-client-query
               source
               (format nil "SELECT plugin,slot_type,datoid=(SELECT oid FROM pg_catalog.pg_database WHERE datname=current_database()),temporary,active,confirmed_flush_lsn,restart_lsn,invalidation_reason,two_phase,failover FROM pg_catalog.pg_replication_slots WHERE slot_name=~a"
                       (logical-sql-literal (logical-subscription-options-actual-slot options))))))
    (when (rest rows) (error "ambiguous source slot metadata"))
    (first rows)))

(defun logical-standard-retire-attempt (options)
  ;; A durable creating/copying intent plus an unguessable name is our ownership
  ;; evidence. PostgreSQL has no slot-owner tag against deliberate replacement.
  (with-pg-clients ((source (logical-startup-source-client options))
                    (replication))
    (let ((row (logical-standard-remote-slot source options)))
      (when row
        (unless (and (equal "pgoutput" (aref row 0)) (equal "logical" (aref row 1))
                     (equal "t" (aref row 2)) (equal "f" (aref row 3))
                     (equal "f" (aref row 4)) (equal "f" (aref row 8))
                     (equal "f" (aref row 9)))
          (error "recorded standard attempt slot is active or incompatible"))
        (setf replication (logical-startup-replication-client options))
        (pg-client-query replication
                         (format nil "DROP_REPLICATION_SLOT ~a" (logical-subscription-options-actual-slot options)))))))

(defun logical-standard-legacy-progress-p (target slot)
  (handler-case (not (null (logical-read-progress target slot)))
    (pg-client-error (condition)
      (if (string= "42P01" (pg-client-error-sqlstate condition)) nil (error condition)))))
