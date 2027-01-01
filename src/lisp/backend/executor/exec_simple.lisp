;;;; Table DDL admission, TRUNCATE and sequence state application.

(in-package #:pg)

(defun refresh-index-ddl-target (name original &optional if-exists)
  "Follow catalog versions of the same locked index, never a replacement."
  (let ((current (lookup-index name)))
    (cond
      ((and current (= (pg-index-oid current) (pg-index-oid original))
            (eql (pg-index-relfilenode current) (pg-index-relfilenode original)))
       current)
      (current
       (ereport "55000" "index \"~a\" changed while waiting for lock" name))
      ((not if-exists)
       (ereport "42704" "index \"~a\" does not exist" name)))))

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
          '(:create-database :drop-database :create-table :drop-table :create-view :drop-view :create-index :drop-index
            :create-function :alter-function :drop-function :comment-function :language-acl :table-acl :alter-index :alter-table :create-sequence :alter-sequence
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
