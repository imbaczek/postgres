;;;; exec_simple.lisp -- Table DDL admission, TRUNCATE, and logical event application.

(in-package #:pg)

(defun check-table-ddl-target (table indexes ast)
  "Recheck the original identities after an ordinary DDL lock wait.
If ATTACH linked an object, leave the ordinary gates before acquiring
the entire hierarchy. No catalog changes or notices may precede this."
  (let ((current (admitted-partition-table table)))
    (case (getf ast :type)
      (:alter-table
       (when (and (partition-table-p current) (partition-constraint-ddl-p ast))
         (invoke-restart 'stage-partition-ddl current (first indexes))))
      (:alter-index
       (let ((index (refresh-index-ddl-target (getf ast :name) (first indexes))))
         (when (or (not (eq current table)) (partition-index-p index))
           (invoke-restart 'stage-partition-ddl index)))))
    (ensure-current-table table)))

(defmacro with-table-ddl ((table &key refresh-snapshot indexes wait-readers ast)
                          &body body)
  "Gate TABLE and INDEXES and revalidate TABLE before publishing BODY.
BODY must revalidate indexes as needed. AST identifies the DDL for a fresh schema
precondition under the write and catalog locks, after acquiring the gates."
  (let* ((table-value (gensym "TABLE-"))
         (index-values (gensym "INDEXES-"))
         (relfilenodes (gensym "RELFILENODES-"))
         (publication
           `(with-write-catalog-locks
              (check-table-ddl-target ,table-value ,index-values ,ast)
              (call-with-logical-ddl-publication-under-lock
               ,ast (lambda () ,@body)))))
    `(with-schema-write-lock
       (let* ((,table-value ,table)
              (,index-values ,indexes)
              (,relfilenodes
                (cons (pg-class-relfilenode ,table-value)
                      (mapcar #'pg-index-relfilenode ,index-values))))
         (with-relation-build-locks (,relfilenodes ,wait-readers)
           ,(if refresh-snapshot
                `(let ((*current-snapshot* (refresh-statement-snapshot)))
                   ,publication)
                publication))))))

(defun ddl-p (ast)
  (member (getf ast :type)
          '(:create-table :drop-table :create-view :drop-view :create-index :drop-index
            :create-function :alter-function :drop-function :comment-function :language-acl :alter-index :alter-table :create-sequence :alter-sequence
            :drop-sequence :apply-sequence-state
            :create-publication :alter-publication
            :drop-publication)))

(defun catalog-change-p (ast)
  "Return whether AST changes durable catalog state, including ANALYZE."
  (or (ddl-p ast) (eq (getf ast :type) :analyze)))

(defun truncate-table-storage-state (table)
  "Capture every storage identity that TRUNCATE must replace under catalog locks."
  (let ((toast (pg-class-toast table)))
    (list (pg-class-relfilenode table)
          (mapcar (lambda (index) (cons index (pg-index-relfilenode index)))
                  (table-indexes table))
          toast
          (when toast (pg-toast-relfilenode toast))
          (when toast (pg-toast-index-relfilenode toast)))))

(defun expand-partition-tables (roots)
  "Expand named tables in the current catalog under its read lock.
Follow membership changes after a wait, never a reused table name."
  (let ((seen (make-hash-table))
        (tables nil))
    (flet ((include (table)
             (unless (gethash (pg-class-oid table) seen)
               (setf (gethash (pg-class-oid table) seen) t)
               (push table tables))))
      (dolist (root roots)
        (let ((table (lookup-table (pg-class-name root))))
          (unless (and table (eql (pg-class-oid table) (pg-class-oid root)))
            (missing-sql-relation (pg-class-name root)))
          (include table)
          (when (pg-class-partitioning table)
            (map nil (lambda (bound) (include (partition-member-table bound)))
                 (partition-descriptor-ranges (pg-class-partitioning table)))))))
    (nreverse tables)))

(defun partition-parent-table (leaf)
  "Resolve the current parent in the transaction's catalog view."
  (let ((bound (pg-class-partition-bound leaf)))
    (when bound
      (or (find-table-by-oid (partition-bound-parent-oid bound))
          (ereport "XX001" "partition ~s has no parent" (pg-class-name leaf))))))

(defun table-family-state (table)
  "Capture the table and B-tree identities before waiting. A commit can
change the index list in place even when the table object stays current."
  (cons table (truncate-table-storage-state table)))

(defun table-family-current-p (captured)
  (loop for (table . state) in captured
        always (and (eq table (lookup-table (pg-class-name table)))
                    (equal state (truncate-table-storage-state table)))))

(defun table-family-lock-nodes (captured include-parents)
  "Keep metadata gates separate from physical storage. Only the second
and third return values are eligible for storage replacement."
  (let ((gates nil) (heaps nil) (trees nil) (parents (make-hash-table)))
    (loop for (table . state) in captured
          do (cond ((pg-class-partitioning table) (setf (gethash (pg-class-oid table) parents) table))
                   (t
                    (when (and include-parents (pg-class-partition-bound table))
                      (let ((oid (partition-bound-parent-oid (pg-class-partition-bound table))))
                        (unless (gethash oid parents)
                          (setf (gethash oid parents) (partition-parent-table table)))))
                    (destructuring-bind (heap indexes toast toast-heap toast-index) state
                      (push heap heaps)
                      (dolist (entry indexes) (push (cdr entry) trees))
                      (when toast (push toast-heap heaps) (push toast-index trees))))))
    (loop for parent being the hash-values of parents
          do (setf gates (nconc (partition-ddl-nodes parent) gates)))
    (values gates heaps trees)))

(defun lock-table-families (roots &key include-parents dependencies)
  "Retain one gate group for the named tables, descendants and storage.
DEPENDENCIES may include other gates in that grant and return a private
plan. If membership changed while waiting, withdraw this attempt's
registrations and gates before waiting for a different group."
  (let ((before (capture-savepoint-relation-access *backend*)))
    (loop repeat 16
          do (multiple-value-bind (tables captured gates heaps trees extra plan)
                 (with-write-lock
                   (let* ((tables (expand-partition-tables roots))
                          (captured (mapcar #'table-family-state tables)))
                     (multiple-value-bind (gates heaps trees) (table-family-lock-nodes captured include-parents)
                       (multiple-value-bind (extra plan) (when dependencies (funcall dependencies tables))
                         (values tables captured gates heaps trees extra plan)))))
               (acquire-transaction-relation-locks (append gates extra heaps trees))
               (when (with-write-lock (table-family-current-p captured))
                 (return (values tables captured heaps trees plan)))
               (restore-savepoint-relation-access *backend* before)
               (check-for-interrupts))
          finally (ereport "40001" "relation set changed repeatedly during DDL"))))

(defun check-no-pending-foreign-key-events (table &key trigger-only-p)
  "Protect pending events against changes on their trigger relation.
Storage replacement also invalidates the other relation captured by the event."
  (let ((oid (pg-class-oid table)))
    (when (loop for (child parent nil nil nil child-tid) in (backend-deferred-foreign-key-checks *backend*)
                  thereis (if trigger-only-p
                              (eql oid (pg-class-oid (if child-tid child parent)))
                              (or (eql oid (pg-class-oid child)) (eql oid (pg-class-oid parent)))))
      (ereport "55006" "cannot change table ~s because it has pending foreign key checks"
               (pg-class-name table)))))

(defun check-table-not-in-use (table command)
  "Relation gates exclude other backends. Also guard against a retained
executor or nested DML in this session. A completed portal can keep
its executor until Close. Reader registrations alone can outlive it."
  (check-dml-target-idle table)
  (when (some (lambda (owner)
                (and (eq *backend* (query-execution-owner-backend owner))
                     (not (query-execution-owner-closed-p owner))
                     (find (pg-class-oid table)
                           (query-execution-owner-binding owner '*query-executor-tables*)
                           :key #'pg-class-oid :test #'eql)))
              (query-execution-owner-reload-state))
    (ereport "55006" "cannot ~a \"~a\" because it is being used by active queries in this session"
             command (pg-class-name table))))

(defun exec-truncate (stream ast)
  "Replace the selected leaf heaps, indexes and TOAST together. Hold
the logical parent gate through commit even for an empty hierarchy."
  (get-current-xid)
  (release-backend-transaction-schema-lease *backend*)
  (acquire-transaction-schema-write-lock *backend*)
  (let ((names nil) (oids nil) (relations nil) (tables nil)
                    (roots (with-write-lock
                             (loop for name in (getf ast :tables)
                                   for table = (resolve-table-or-error name t)
                                   when (and (pg-class-partitioning table)
                                             (member name (getf ast :only-tables) :test #'equal))
                                     do (ereport "42809" "cannot truncate only a partitioned table")
                                   collect table))))
    (multiple-value-bind (targets captured heaps index-nodes) (lock-table-families roots)
      (dolist (target targets)
        (check-no-pending-foreign-key-events target)
        (check-table-not-in-use target "TRUNCATE")
        (dolist (reference (referencing-foreign-keys target))
          (unless (member (car reference) targets :test #'eq)
            (ereport "0A000" "cannot truncate a table referenced in a foreign key constraint"))))
      (with-btree-relation-locks (index-nodes)
        (with-write-catalog-locks
          (unless (table-family-current-p captured)
            (ereport "55000" "relation changed while waiting for truncate lock"))
          (dolist (node (append heaps index-nodes))
            (transaction-replace-relation node))
          (accept-relation-catalog-changes)
          (dolist (table targets)
            (unless (pg-class-partitioning table)
              (note-maintenance-storage-reset (pg-class-relfilenode table) :truncate-p t)
              (dolist (index (table-indexes table))
                (initialize-index-storage index))
              (let* ((toast (pg-class-toast table))
                     (node (and toast (pg-toast-relfilenode toast))))
                (when toast
                  ;; TOAST gets new storage but retains changes from earlier
                  ;; commands in this transaction.
                  (note-maintenance-storage-reset node :rewrite-from node)
                  (btree-init (pg-toast-index-relfilenode toast))))
              (push (copy-seq (pg-class-name table)) names)
              (push (pg-class-oid table) oids)
              (push table tables)
              (push (logical-relation-description table) relations))))))
    (when tables
      (logical-note-transaction-event
       :truncate (list :tables (nreverse names) :relation-oids (nreverse oids)
                       :relations (nreverse relations))
       :publication-selection
       (with-write-lock (logical-capture-publications (nreverse tables) :truncate)))))
  (send-command-complete stream "TRUNCATE TABLE"))

(defun exec-apply-sequence-state (stream ast)
  (let* ((state (getf ast :state))
         (name (getf state :name))
         (oid (getf state :oid))
         (definition (getf state :definition))
         (last (getf state :last))
         (called (getf state :called))
         (db (current-database))
         (previous nil))
    (unless (and (stringp name)
                 (and (integerp oid) (<= 1 oid #xFFFFFFFF))
                 (stringp definition)
                 (sequence-value-range-p last)
                 (member called '(t nil)))
      (ereport "08P01" "invalid replicated sequence state"))
    (call-with-logical-ddl-durability-rollback
     ast
     (lambda ()
       (when previous
         (setf (gethash name (database-sequences db)) previous)))
     (lambda ()
       (let ((sequence (gethash name (database-sequences db))))
         (unless sequence
           (ereport "42P01" "replicated sequence \"~a\" does not exist" name))
         (unless (string= definition (catalog-sequence-definition-sql sequence))
           (ereport "55000"
                    "replicated sequence \"~a\" definition does not match publisher"
                    name))
         ;; Sequence state events carry values only. ALTER SEQUENCE is a
         ;; separate ordered DDL event and must establish matching definitions.
         (setf previous (copy-pg-sequence sequence)
               (pg-sequence-last-value sequence) last
               (pg-sequence-called-p sequence) called)
         (save-catalog :final-ddl-p t :logical-event (logical-sequence-state-event name)))))
    (send-command-complete stream "APPLY LOGICAL EVENT")))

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
