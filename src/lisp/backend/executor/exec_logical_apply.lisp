;;;; Validate and execute logical DDL through ordinary statement dispatch.

(in-package #:pg)

(defun logical-event-ddl-ast (payload)
  (getf (logical-validate-ddl-event-envelope
         (logical-read-data-string payload))
        :ast))

(defun logical-event-sequence-state-ast (payload)
  (let* ((state (logical-read-data-string payload))
         (source-database-oid (getf state :database-oid)))
    (unless (and (integerp source-database-oid)
                 (<= 1 source-database-oid #xFFFFFFFF))
      (ereport "08P01" "invalid replicated sequence event database"))
    (list :type :apply-sequence-state :state state)))

(defun reject-logical-transaction-ddl-private-table (name)
  (when (and *applying-transaction-ddl* (logical-private-metadata-table-name-p name))
    (ereport "42501" "replicated DDL cannot target subscriber metadata relation ~s" name)))

(defun exec-apply-logical-transaction-ddl (stream payload)
  "Stage an ordered operation or record the schema contract for target commit."
  (unless (and (backend-explicit *backend*) (eq (backend-state *backend*) :in-progress))
    (ereport "25001" "transactional logical DDL requires an explicit apply transaction"))
  (multiple-value-bind (ast contract) (logical-decode-transaction-ddl payload)
    (let* ((transaction (backend-catalog-transaction *backend*))
           (state (and transaction (catalog-transaction-logical-apply-state transaction))))
      (cond
        (contract
         (unless (eq state :pending)
           (ereport "08P01" "unexpected transactional logical DDL schema contract"))
         (setf (catalog-transaction-logical-apply-state transaction) contract))
        (ast
         (when (consp state)
           (ereport "08P01" "transactional logical DDL follows its schema contract"))
         (let ((*applying-transaction-ddl* t))
           (recovery-check-statement ast)
           (execute-in-transaction (make-broadcast-stream) ast))
         (setf (catalog-transaction-logical-apply-state
                (backend-catalog-transaction *backend*)) :pending)))))
  (send-command-complete stream "APPLY LOGICAL EVENT"))

(defun exec-apply-logical-event (stream command)
  (unless (and *backend*
               (string= (or (backend-application-name *backend*) "")
                        "pg-lisp-subscribe-apply"))
    (ereport "42501" "APPLY LOGICAL EVENT is restricted to the replication worker"))
  (let ((key (getf command :event-key))
        (lsn (getf command :event-lsn))
        (payload (getf command :payload)))
    (unless (and (stringp key) (<= 1 (length key) 1024)
                 (integerp lsn) (<= 1 lsn #xFFFFFFFFFFFFFFFF)
                 (stringp payload))
      (ereport "08P01" "invalid logical replication event envelope"))
    (when (string= key "transaction-ddl")
      (return-from exec-apply-logical-event
        (exec-apply-logical-transaction-ddl stream payload)))
    (when (or (backend-explicit *backend*) (not (eq (backend-state *backend*) :idle)))
      (ereport "25001" "APPLY LOGICAL EVENT cannot run inside a transaction block"))
    (sb-thread:with-mutex (*logical-event-apply-lock*)
      (let* ((db (current-database))
             (last-lsn (with-write-lock
                         (gethash key
                                  (database-applied-logical-event-ids db)))))
        (when (and last-lsn (>= last-lsn lsn))
          (send-command-complete stream "APPLY LOGICAL EVENT")
          (return-from exec-apply-logical-event nil)))
      (let* ((envelope (logical-read-data-string payload))
             (kind (if (getf envelope :ast) :ddl :sequence-state))
             (schema-contract
               (when (eq kind :ddl)
                 (logical-validate-ddl-event-envelope envelope)))
             (event-ast (ecase kind
                          (:ddl (getf schema-contract :ast))
                          (:sequence-state
                           (logical-event-sequence-state-ast payload))))
             (*logical-event-apply-id* (cons key lsn))
             (*logical-event-schema-contract* schema-contract))
        ;; The subscriber's precondition is checked inside the schema write
        ;; lease; save-catalog checks the expected post-shape before WAL commit.
        ;; This follows the apply-then-feedback ordering in logical/worker.c.
        (execute-in-transaction (make-broadcast-stream) event-ast)))
    (send-command-complete stream "APPLY LOGICAL EVENT")))
