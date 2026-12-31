;;;; Apply transactional events and acknowledge only durable target progress.

(in-package #:pg)

(defun logical-progress-transaction-commit (runtime commit-lsn)
  (let* ((options (logical-subscription-runtime-options runtime))
         (slot (logical-subscription-options-slot-name options))
         (target (logical-subscription-runtime-target runtime))
         (lsn-text (wal-format-lsn commit-lsn)))
    ;; Match apply_handle_commit_internal(): the source transaction and its
    ;; applied-origin marker commit atomically on the subscriber.
    (if (eq (logical-subscription-options-mode options) :standard)
        (logical-standard-save-lsn target options lsn-text)
        (logical-replace-progress-row target slot lsn-text "ready" nil))
    (logical-test-failpoint :before-target-commit slot commit-lsn)
    (logical-target-query target "COMMIT")
    (setf (logical-subscription-runtime-current-lsn runtime) commit-lsn
          (logical-subscription-runtime-transaction-open-p runtime) nil
          (logical-subscription-runtime-source-xid runtime) nil)
    ;; walsender.c only learns this position from the reply sent after local
    ;; COMMIT; a retry starts from the durable target marker if this point dies.
    (logical-test-failpoint
     :after-target-commit-before-feedback slot commit-lsn)
    (pg-client-send-standby-status
     (logical-subscription-runtime-source-client runtime) commit-lsn)))

(defun logical-progress-keepalive (runtime wal-end)
  "Reply to a keepalive without treating WAL-END as an applied position."
  ;; WalSndKeepalive() in walsender.c reports the publisher's end, which may
  ;; include events the subscriber has not applied. logical/worker.c advances
  ;; confirmation only through LogicalConfirmReceivedLocation() after commit.
  (declare (ignore wal-end))
  (pg-client-send-standby-status
   (logical-subscription-runtime-source-client runtime)
   (logical-subscription-runtime-current-lsn runtime)))

(defun logical-advance-progress-from-scan (runtime lsn)
  "Commit and acknowledge a safe frontier returned by the WAL reader."
  (let* ((current (logical-subscription-runtime-current-lsn runtime))
         (options (logical-subscription-runtime-options runtime))
         (slot (logical-subscription-options-slot-name options)))
    (unless (and (integerp current) (integerp lsn) (>= lsn current))
      (error "safe logical scan progress moved backwards"))
    (when (> lsn current)
      ;; Commit the marker before feedback, as in logical/worker.c's
      ;; LogicalConfirmReceivedLocation() ordering.
      (logical-persist-progress
       (logical-subscription-runtime-target runtime)
       slot (wal-format-lsn lsn) "ready" nil)
      (setf (logical-subscription-runtime-current-lsn runtime) lsn))
    (logical-test-failpoint :after-scan-progress-before-feedback slot lsn)
    (pg-client-send-standby-status
     (logical-subscription-runtime-source-client runtime)
     (logical-subscription-runtime-current-lsn runtime))))

(defun logical-standalone-event-key (options database-oid)
  (format nil "~a:~d:~a:~a:~d:~a"
          (logical-subscription-options-source-host options)
          (logical-subscription-options-source-port options)
          (logical-subscription-options-source-database options)
          (logical-subscription-options-source-identity options)
          database-oid
          (logical-subscription-options-slot-name options)))

(defun logical-apply-standalone-event (runtime lsn payload)
  (let* ((data (logical-read-data-string payload))
         (database-oid (getf data :database-oid))
         (options (logical-subscription-runtime-options runtime))
         (target (logical-subscription-runtime-target runtime))
         (slot (logical-subscription-options-slot-name options)))
    (unless (and (integerp database-oid) (<= 1 database-oid #xFFFFFFFF))
      (error "logical event has an invalid source database OID"))
    (logical-test-failpoint :before-standalone-event-apply slot lsn)
    (logical-target-query
     target
     (format nil "APPLY LOGICAL EVENT ~a ~d ~a"
             (logical-sql-literal
              (logical-standalone-event-key options database-oid))
             lsn (logical-sql-literal payload)))
    ;; APPLY commits the catalog state and event high-water before progress.
    ;; Retries after this point deduplicate in save-catalog.
    (logical-test-failpoint
     :after-standalone-target-apply-before-progress slot lsn)
    (logical-persist-progress target slot (wal-format-lsn lsn) "ready" nil)
    (setf (logical-subscription-runtime-current-lsn runtime) lsn)
    (logical-test-failpoint
     :after-standalone-progress-before-feedback slot lsn)
    (pg-client-send-standby-status
     (logical-subscription-runtime-source-client runtime) lsn)))

(defun logical-truncate-target-tables (runtime names)
  "Apply one TRUNCATE operation with shared fault boundaries for all its tables."
  (when names
    (dolist (name names)
      (logical-test-failpoint :before-row-change :truncate name))
    (logical-target-query
     (logical-subscription-runtime-target runtime)
     (format nil "TRUNCATE TABLE ~{~a~^, ~}" (mapcar #'catalog-sql-quote-ident names)))
    (dolist (name names)
      (logical-test-failpoint :after-row-change :truncate name))))

(defun logical-apply-truncate-message (runtime payload)
  (let* ((data (logical-read-data-string payload))
         (tables (getf data :tables))
         (options (logical-subscription-runtime-options runtime)))
    (unless (and (listp tables) (every #'stringp tables))
      (error "invalid pgoutput TRUNCATE message payload"))
    (logical-truncate-target-tables
     runtime (remove-if-not
              (lambda (name)
                (member name (logical-subscription-options-tables options) :test #'string=))
              tables))))

(defun logical-apply-truncate-relations (runtime oids)
  (unless (logical-subscription-runtime-transaction-open-p runtime)
    (error "pgoutput TRUNCATE appeared outside a transaction"))
  (let ((relations (loop for oid in oids
                         collect (or (gethash oid (logical-subscription-runtime-relations runtime))
                                     (error "pgoutput TRUNCATE has no Relation metadata")))))
    (logical-truncate-target-tables
     runtime (loop for relation in relations
                   when (logical-relation-selected-p runtime relation)
                     collect (pgoutput-relation-name relation)))))

(defun logical-apply-transaction-ddl-message (runtime lsn payload transactional-p)
  "Apply DDL in the transaction opened by the matching native Begin message."
  (unless (and (logical-subscription-runtime-transactional-ddl-p runtime)
               transactional-p
               (logical-subscription-runtime-transaction-open-p runtime)
               (eql lsn (logical-subscription-runtime-final-lsn runtime)))
    (error "transactional logical DDL does not match its Begin message"))
  (logical-target-query
   (logical-subscription-runtime-target runtime)
   (if (< (length payload) *logical-wire-field-spill-threshold*)
       (format nil "APPLY LOGICAL EVENT 'transaction-ddl' ~d ~a"
               lsn (logical-sql-literal payload))
       (make-pg-client-query-plan
        :writer (lambda (out)
                  (format out "APPLY LOGICAL EVENT 'transaction-ddl' ~d " lsn)
                  (logical-write-value-literal out 25 payload))))))

(defun logical-pgoutput-apply-operation (runtime operation)
  (let ((kind (first operation)))
    (case kind
      (#\B
       (when (logical-subscription-runtime-transaction-open-p runtime)
         (error "nested pgoutput transaction"))
       (when (and (not (eq (logical-subscription-options-mode
                            (logical-subscription-runtime-options runtime)) :standard))
                  (<= (third operation) (or (logical-subscription-runtime-current-lsn runtime) 0)))
         (error "native Begin LSN must advance subscriber progress"))
       (logical-target-query (logical-subscription-runtime-target runtime) "BEGIN")
       (setf (logical-subscription-runtime-transaction-open-p runtime) t
             (logical-subscription-runtime-source-xid runtime)
             (second operation)
             (logical-subscription-runtime-final-lsn runtime)
             (third operation)))
      (#\R
       (let ((relation (second operation)))
         (setf (gethash (pgoutput-relation-oid relation)
                        (logical-subscription-runtime-relations runtime)) relation)
         (logical-validate-stream-relation runtime relation)))
      ((#\I #\U #\D)
       (unless (logical-subscription-runtime-transaction-open-p runtime)
         (error "pgoutput row change appeared outside a transaction"))
       (let* ((oid (second operation))
              (relation (gethash oid
                                 (logical-subscription-runtime-relations runtime))))
         (unless relation (error "pgoutput row message has no Relation metadata"))
         (logical-test-failpoint
          :before-row-change kind (pgoutput-relation-name relation))
         (ecase kind
           (#\I (logical-apply-insert-tuple runtime relation (third operation)))
           (#\U (logical-apply-update-tuples runtime relation (third operation) (fourth operation) (fifth operation)))
           (#\D (logical-apply-delete-tuple runtime relation (third operation) (fourth operation))))
         (logical-test-failpoint
          :after-row-change kind (pgoutput-relation-name relation))))
      (#\T (logical-apply-truncate-relations runtime (second operation)))
      (#\M
       (when (eq (logical-subscription-options-mode
                  (logical-subscription-runtime-options runtime)) :standard)
         (error "standard subscriber does not accept extension Message events"))
       (destructuring-bind (message-kind prefix lsn content transactional-p) operation
         (declare (ignore message-kind))
         (cond
           ((string= prefix "pg_lisp/truncate")
            (unless (logical-subscription-runtime-transaction-open-p runtime)
              (error "pgoutput TRUNCATE message is outside a transaction"))
            (progn
              (unless transactional-p
                (error "pgoutput TRUNCATE message is not transactional"))
              (logical-apply-truncate-message runtime content)))
           ((string= prefix "pg_lisp/transaction-ddl")
            (logical-apply-transaction-ddl-message runtime lsn content transactional-p))
           ((member prefix '("pg_lisp/ddl" "pg_lisp/sequence-state")
                    :test #'string=)
            (when (logical-subscription-runtime-transaction-open-p runtime)
              (error "catalog event unexpectedly appears inside a transaction"))
            (logical-apply-standalone-event runtime lsn content))
           ((string= prefix "pg_lisp/progress")
            (when (logical-subscription-runtime-transaction-open-p runtime)
              (error "safe progress Message appeared inside a transaction"))
            (unless (string= content "")
              (error "safe progress Message must have empty content"))
            (logical-advance-progress-from-scan runtime lsn))
           (t (error "unsupported pgoutput Message prefix ~s" prefix)))))
      (#\C
       (unless (logical-subscription-runtime-transaction-open-p runtime)
         (error "invalid pgoutput Commit message"))
       (unless (eql (logical-subscription-runtime-final-lsn runtime) (third operation))
         (error "pgoutput Commit LSN does not match Begin final LSN"))
       ;; Native messages identify one WAL terminal. Standard pgoutput reports
       ;; its commit and end positions independently.
       (when (and (not (eq (logical-subscription-options-mode
                            (logical-subscription-runtime-options runtime)) :standard))
                  (not (eql (second operation) (third operation))))
         (error "native Commit LSN fields do not match"))
       (logical-progress-transaction-commit
        runtime (second operation))
       (setf (logical-subscription-runtime-final-lsn runtime) nil))
      (otherwise (error "unsupported pgoutput message ~s" kind)))))
