;;;; Lock the affected relation families and stage table or index removal.

(in-package #:pg)

(defun stage-removed-partitions (transaction tables)
  "Remove dropped leaf bounds from each surviving parent once.
Dropping the parent itself already owns the complete descendant set."
  (let ((dropped (make-hash-table))
        (parents (make-hash-table)))
    (dolist (table tables)
      (setf (gethash (pg-class-oid table) dropped) t))
    (dolist (table tables)
      (let* ((bound (pg-class-partition-bound table))
             (oid (when bound (partition-bound-parent-oid bound))))
        (when (and oid (not (gethash oid dropped)) (not (gethash oid parents)))
          (setf (gethash oid parents) (partition-parent-table table)))))
    (loop for parent being the hash-values of parents
          for ranges = (partition-descriptor-ranges (pg-class-partitioning parent))
          do (check-dml-target-idle parent)
             (stage-partition-ranges transaction parent
                                     (remove-if (lambda (bound) (gethash (partition-bound-oid bound) dropped))
                                                ranges)))))

(defun object-drop-dependencies (transaction tables &optional indexes)
  "Include every affected storage gate before starting a cascading drop."
  (let* ((roots (or indexes (append tables (loop for table in tables append (table-indexes table)))))
         (plan (multiple-value-list (plan-stored-regclass-cascade transaction roots))))
    (values (append (loop for (child) in (drop-target-foreign-keys tables indexes)
                          collect (pg-class-relfilenode child))
                    (cascade-index-relation-locks (fourth plan))
                    (loop for dependency in (third plan)
                          for table = (first dependency)
                          append (if (pg-class-partitioning table)
                                     (partition-ddl-nodes table)
                                     (list (pg-class-relfilenode table)))))
            plan)))

(defun stage-object-drop-dependencies (transaction objects cascade-p cascade)
  "Check dependent views and stored expressions before removing any targets."
  (if cascade-p
      (apply #'stage-stored-regclass-cascade transaction cascade)
      (check-stored-regclass-drop-dependencies (catalog-transaction-database transaction) objects))
  (stage-dependent-view-drops transaction objects cascade-p))

(defun stage-table-drops (transaction roots cascade-p)
  "Drop each target and owned index in one catalog image. A leaf drop
also edits its parent, even for an autocommit DROP of one table."
  (multiple-value-bind (tables captured heaps trees cascade)
      (lock-table-families roots :include-parents t
                                 :dependencies (when cascade-p
                                                 (lambda (tables)
                                                   (object-drop-dependencies transaction tables))))
    (declare (ignore heaps trees))
    (let ((database (catalog-transaction-database transaction)))
      (with-write-catalog-locks
        (unless (table-family-current-p captured)
          (ereport "40001" "relation set changed during DROP TABLE"))
        (dolist (table tables)
          (reject-logical-transaction-ddl-private-table (pg-class-name table))
          (check-table-not-in-use table "DROP TABLE")
          (check-no-pending-foreign-key-events table :trigger-only-p t)
          (when (catalog-explicit-publication-table-p database table)
            (ereport "0A000" "transactional DROP TABLE does not yet support explicit publication membership")))
        (admit-staged-catalog-change transaction)
        (let ((hierarchy (some #'partition-table-p tables))
              (objects (append tables (loop for table in tables append (table-indexes table)))))
          (when hierarchy (admit-partition-ddl transaction))
          (stage-object-drop-dependencies transaction objects cascade-p cascade)
          (stage-dependent-foreign-key-drops transaction (drop-target-foreign-keys tables) cascade-p)
          (when hierarchy (stage-removed-partitions transaction tables)))
        (dolist (table tables)
          (catalog-transaction-stage transaction :table (pg-class-name table) nil)))
      (capture-staged-transaction-ddl (transaction)
        (list :type :drop-table :names (mapcar #'pg-class-name tables))))))

(defun exec-stage-drop-table (stream ast &optional captured)
  (let* ((transaction (begin-catalog-ddl))
         (targets (or captured
                      (with-write-lock
                        (loop for reference in (remove-duplicates (getf ast :names) :test #'equal :from-end t)
                              collect (cons reference (lookup-sql-user-relation reference t))))))
         (tables (remove nil (mapcar #'cdr targets))))
    (dolist (target targets)
      (unless (or (cdr target) (getf ast :if-exists))
        (ereport "42P01" "table ~s does not exist" (car target))))
    (when tables (stage-table-drops transaction tables (getf ast :cascade)))
    (dolist (target targets)
      (unless (cdr target)
        (send-notice stream (format nil "table ~s does not exist, skipping" (car target))))))
  (send-command-complete stream "DROP TABLE"))

(defun index-drop-objects (roots tables &optional constraint)
  "Include indexes attached to the named parent indexes. A local index
can become attached while DROP waits for the owning table."
  (let* ((named (loop for index in roots collect (refresh-index-ddl-target (pg-index-name index) index)))
         (parents (loop for index in named when (pg-index-partitioned-p index) collect (pg-index-oid index))))
    (dolist (index named)
      (let ((parent (pg-index-parent-index-oid index)))
        (when (and parent (not (member parent parents)))
          (when (and constraint (pg-index-constraint-p (find-index-by-oid parent)))
            (ereport "42P16" "cannot drop inherited constraint ~s of relation ~s"
                     (pg-index-name index) (pg-class-name (first tables))))
          (ereport "2BP01" "cannot drop index ~s because a partitioned index requires it" (pg-index-name index)))))
    (when parents
      (dolist (table tables)
        (dolist (index (table-indexes table))
          (when (and (member (pg-index-parent-index-oid index) parents)
                     (not (find (pg-index-oid index) roots :key #'pg-index-oid)))
            (push index named)))))
    named))

(defun stage-index-drops (transaction roots cascade-p &optional constraint)
  "Retain the owning tables and the index hierarchy through publication.
CONSTRAINT is the constraint index requested by ALTER TABLE, if any."
  (let ((owners (with-write-lock
                  (remove-duplicates
                   (loop for index in roots
                         collect (or (find-table-by-oid (pg-index-table-oid index))
                                     (ereport "42704" "index ~s no longer exists" (pg-index-name index))))
                   :key #'pg-class-oid))))
    (multiple-value-bind (tables captured heaps trees cascade)
        (lock-table-families owners
                             :dependencies
                             (when cascade-p
                               (lambda (tables)
                                 (object-drop-dependencies transaction tables (index-drop-objects roots tables)))))
      (declare (ignore heaps trees))
      (with-write-catalog-locks
        (unless (table-family-current-p captured)
          (ereport "40001" "relation set changed during DROP INDEX"))
        (let ((indexes (index-drop-objects roots tables constraint)))
          (dolist (table tables)
            (check-table-not-in-use table "DROP INDEX")
            (reject-logical-transaction-ddl-private-table (pg-class-name table)))
          (dolist (index indexes)
            (when (and (pg-index-constraint-p index)
                       (not (and constraint
                                 (or (eql (pg-index-oid constraint) (pg-index-oid index))
                                     (eql (pg-index-oid constraint) (pg-index-parent-index-oid index)))))
                       (not (and cascade-p (pg-index-parent-index-oid index))))
              (ereport "2BP01" "cannot drop index ~s because a table constraint requires it" (pg-index-name index))))
          (admit-staged-catalog-change transaction)
          (when (some #'partition-index-p indexes) (admit-partition-ddl transaction))
          (stage-object-drop-dependencies transaction indexes cascade-p cascade)
          (stage-dependent-foreign-key-drops transaction (drop-target-foreign-keys tables indexes) cascade-p)
          (dolist (index indexes)
            (catalog-transaction-stage transaction :index (pg-index-name index) nil))
          (accept-relation-catalog-changes))))))

(defun exec-stage-drop-index (stream ast)
  "Retain admission while staging a drop of index metadata and storage."
  (let* ((transaction (begin-catalog-ddl))
         (entries (with-write-lock
                    (loop for name in (remove-duplicates (getf ast :names) :test #'equal :from-end t)
                          collect (cons name (lookup-index name)))))
         (indexes (remove nil (mapcar #'cdr entries))))
    (dolist (entry entries)
      (unless (or (cdr entry) (getf ast :if-exists))
        (ereport "42704" "index ~s does not exist" (car entry))))
    (when indexes
      (stage-index-drops transaction indexes (getf ast :cascade))
      (capture-staged-transaction-ddl (transaction)
        (list :type :drop-index :names (mapcar #'pg-index-name indexes))))
    (loop for (name . index) in entries
          unless index do (send-notice stream (format nil "index ~s does not exist, skipping" name))))
  (send-command-complete stream "DROP INDEX"))
