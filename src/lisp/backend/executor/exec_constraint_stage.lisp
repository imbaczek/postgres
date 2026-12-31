;;;; Build constraint indexes and stage foreign keys in the transaction's private catalog.

(in-package #:pg)

(defun stage-built-index (transaction index routine-bindings)
  "Recheck the build inputs and retain them until the catalog commit."
  (validate-index-build-routine-bindings routine-bindings #'sql-stored-routine-by-oid)
  (validate-index-build-logical-capture routine-bindings (catalog-transaction-database transaction))
  (catalog-transaction-stage transaction :index (pg-index-name index) index
                             :index-routine-bindings routine-bindings))

(defun stage-physical-index (transaction table index &optional populated-p routine-bindings)
  "Own the new fork before the build. Only an empty new table can skip the scan."
  (catalog-transaction-create-storage (pg-index-relfilenode index) index)
  (if populated-p
      (build-index-entries index table :unique (pg-index-unique-p index) :name (pg-index-name index))
      (setf (pg-index-valid-p index) t))
  (with-write-catalog-locks
    (stage-built-index transaction index routine-bindings)))

(defun prepare-partition-index (parent index)
  "A parent index describes matching leaf indexes. A local unique index
can enforce the parent rule only when its keys determine the partition."
  (unless (index-covers-partition-key-p index (pg-class-partitioning parent))
    (ereport "0A000" "unique constraint on partitioned table must include all partitioning columns"))
  (setf (pg-index-partitioned-p index) t
        (pg-index-relfilenode index) nil)
  index)

(defun stage-partition-parent-index (transaction index)
  "Stage a storage-free parent under the catalog locks.
Its children remain private until the whole hierarchy commits."
  (setf (pg-index-valid-p index) t)
  (catalog-transaction-stage transaction :index (pg-index-name index) index))

(defun stage-new-table-constraint-indexes (transaction table columns constraints)
  "Create private empty B-trees for a newly staged table's key constraints."
  (let* ((database (catalog-transaction-database transaction))
         (table-name (pg-class-name table))
         (indexes (remove-if-not (lambda (constraint) (member (getf constraint :kind) '(:primary :unique)))
                                 constraints))
         (reserved-names (table-constraint-reserved-names columns constraints))
         (not-null-reservations (table-not-null-reserved-names columns constraints))
         (inline (loop for column in columns
                       for primary = (getf column :primary)
                       when (or primary (getf column :unique))
                         collect (list :kind (if primary :primary :unique)
                                       :name (getf column (if primary :primary-name :unique-name))
                                       :columns (list (getf column :name))
                                       :nulls-not-distinct (and (not primary)
                                                                (getf column :nulls-not-distinct))))))
    (when (> (count :primary (append inline indexes) :key (lambda (c) (getf c :kind))) 1)
      (ereport "42P16" "multiple primary keys for table ~s are not allowed" table-name))
    (flet ((name-in-use-p (db name)
             (declare (ignore db))
             (staged-relation-name-in-use-p transaction name)))
      (dolist (constraint (append inline indexes))
        (let ((index
                (with-write-catalog-locks
                  (let* ((primary (eq (getf constraint :kind) :primary))
                         (attnums (resolve-attnums table (getf constraint :columns)))
                         (include (resolve-attnums table (getf constraint :include)))
                         (name (or (getf constraint :name)
                                   (if primary
                                       (generate-index-name database table-name "pkey" reserved-names #'name-in-use-p)
                                       (generate-unique-index-name database table-name table (append attnums include)
                                                                   reserved-names #'name-in-use-p)))))
                    (check-distinct-constraint-columns table attnums primary)
                    (check-index-definition table attnums)
                    (when primary
                      (dolist (attnum attnums)
                        (catalog-set-column-not-null table (aref (pg-class-columns table) (1- attnum))
                                                     t nil not-null-reservations database)))
                    (when (name-in-use-p database name)
                      (ereport "42P07" "relation ~s already exists" name))
                    (when (table-constraint-name-used-p table name)
                      (ereport "42710" "constraint ~s for relation ~s already exists" name table-name))
                    (make-index-object (allocate-oid) name table attnums
                                       :unique t :primary primary :constraint t :include-columns include
                                       :nulls-not-distinct (getf constraint :nulls-not-distinct))))))
          (if (pg-class-partitioning table)
              (progn
                (prepare-partition-index table index)
                (with-write-catalog-locks
                  (stage-partition-parent-index transaction index)))
              (stage-physical-index transaction table index)))))))

(defun validate-existing-foreign-key (child parent constraint index)
  "Validate a frozen child heap against the referenced index after both writer gates drain."
  (let ((demand (cons child (pg-foreign-key-columns constraint)))
        (probe (prepare-child-foreign-key-probe constraint parent index))
        (cid (1+ (backend-command-id *backend*))))
    (with-fresh-command-snapshot (snapshot cid)
      (heapam-scan
       (pg-class-relfilenode child) (pg-class-columns child) snapshot
       (lambda (tuple)
         (check-for-interrupts)
         (let ((row (htup-values (materialize-select-tuple child tuple snapshot :demand demand))))
           (multiple-value-bind (key status) (encode-child-foreign-key probe row)
             (unless (or (eq status :null)
                         (and (eq status :key) (foreign-key-parent-visible-p parent index key snapshot)))
               (ereport "23503" "insert or update on table ~s violates foreign key constraint ~s"
                        (pg-class-name child) (pg-foreign-key-name constraint))))))))))

(defun admit-staged-foreign-key-ddl (transaction)
  (admit-staged-catalog-change transaction)
  (when (catalog-transaction-capture-ddl-p transaction)
    (ereport "0A000" "foreign key DDL is unsupported during logical capture")))

(defun check-supported-foreign-key-options (constraint)
  (unless (and (member (pg-foreign-key-match-type constraint) '(:simple :full))
               (member (pg-foreign-key-update-action constraint) '(:no-action :restrict :cascade :set-null :set-default))
               (member (pg-foreign-key-delete-action constraint) '(:no-action :restrict :cascade :set-null :set-default)))
    (ereport "0A000" "requested foreign key options are not supported")))

(defun prepare-staged-foreign-key (transaction child parent &optional definition)
  "Hold both relation gates to transaction end for ADD or VALIDATE.
ADD supplies DEFINITION and needs detached descriptors. Both paths release
the catalog locks before scanning the child."
  (acquire-transaction-relation-locks
   (append (catalog-relation-storage-nodes child)
           (catalog-relation-storage-nodes parent)))
  (with-write-catalog-locks
    (ensure-current-table child)
    (ensure-current-table parent)
    (when definition
      (reject-logical-transaction-ddl-private-table (pg-class-name child)))
    (admit-staged-foreign-key-ddl transaction)
    (multiple-value-prog1
        (when definition
          (let* ((replacement (copy-pg-class child))
                 (constraint (cook-foreign-key child parent definition (allocate-oid)))
                 (index (find-index-by-oid (pg-foreign-key-referenced-index-oid constraint))))
            (check-supported-foreign-key-options constraint)
            (assign-foreign-key-trigger-oids constraint)
            (values replacement constraint index)))
      (catalog-transaction-observe-table transaction parent))))

(defun exec-stage-add-foreign-key (stream ast)
  "Retain both relation gates until the validating descriptor commits."
  (let* ((transaction (begin-catalog-ddl))
         (definition (getf ast :foreign-key))
         (child (with-write-lock (lookup-sql-user-relation (getf ast :table)))))
    (cond
      (child
       (let ((parent (with-write-lock (resolve-table-or-error (getf definition :referenced-table)))))
         (multiple-value-bind (replacement constraint index)
             (prepare-staged-foreign-key transaction child parent definition)
           (when (pg-foreign-key-validated-p constraint)
             (validate-existing-foreign-key child parent constraint index))
           (push constraint (pg-class-foreign-keys replacement))
           (with-write-catalog-locks
             (catalog-transaction-stage transaction :table (pg-class-name child) replacement)))))
      ((getf ast :if-exists)
       (send-notice stream (format nil "relation ~s does not exist, skipping" (getf ast :table))))
      (t (ereport "42P01" "relation ~s does not exist" (getf ast :table)))))
  (send-command-complete stream "ALTER TABLE"))

(defun exec-stage-validate-foreign-key (stream ast)
  "Replace the constraint's validation flag only after scanning a stable pair of relations."
  (let* ((transaction (begin-catalog-ddl))
         (name (getf ast :constraint-name))
         (child (with-write-lock (resolve-table-or-error (getf ast :table))))
         (constraint (find name (pg-class-foreign-keys child) :key #'pg-foreign-key-name :test #'string=)))
    (unless constraint
      (ereport "42704" "constraint ~s of relation ~s does not exist" name (pg-class-name child)))
    (unless (pg-foreign-key-validated-p constraint)
      (multiple-value-bind (parent index)
          (with-write-lock
            (values (find-table-by-oid (pg-foreign-key-referenced-table-oid constraint))
                    (find-index-by-oid (pg-foreign-key-referenced-index-oid constraint))))
        (prepare-staged-foreign-key transaction child parent)
        (validate-existing-foreign-key child parent constraint index)
        (with-write-catalog-locks
          (let ((replacement (copy-pg-class child))
                (validated (copy-pg-foreign-key constraint)))
            (setf (pg-foreign-key-validated-p validated) t
                  (pg-class-foreign-keys replacement)
                  (substitute validated constraint (pg-class-foreign-keys child)))
            (catalog-transaction-stage transaction :table (pg-class-name child) replacement))))))
  (send-command-complete stream "ALTER TABLE"))

(defun stage-new-table-foreign-keys (transaction child definitions)
  "Resolve references after the new table's indexes are staged."
  (let ((references
          (with-write-lock
            (loop for definition in definitions
                  collect (cons definition
                                (resolve-table-or-error (getf definition :referenced-table)))))))
    (acquire-transaction-relation-locks
     (loop for (nil . parent) in references
           unless (eq child parent) append (catalog-relation-storage-nodes parent)))
    (with-write-catalog-locks
      (dolist (reference references)
        (let ((parent (cdr reference)))
          (ensure-current-table parent)
          (catalog-transaction-observe-table transaction parent)
          (let ((constraint (cook-foreign-key child parent (car reference) (allocate-oid))))
            (check-supported-foreign-key-options constraint)
            (assign-foreign-key-trigger-oids constraint)
            (push constraint (pg-class-foreign-keys child))))))))

(defun surviving-self-reference-p (constraint table attnum)
  "Check the current ALTER TABLE descriptor. A prior action may already
have dropped the key and this action drops any constraint on ATTNUM."
  (and (not (member attnum (pg-foreign-key-columns constraint)))
       (find (pg-foreign-key-oid constraint)
             (pg-class-foreign-keys table) :key #'pg-foreign-key-oid)))

(defun drop-target-foreign-keys (tables &optional indexes attnum)
  "Collect the foreign keys which survive removal of their referenced key.
For an index drop, restrict the search to INDEXES. When dropping a column
or whole tables, omit constraints removed with the owning attribute or table."
  (when (or indexes (null attnum))
    (loop for table in tables
          append (loop for entry in (referencing-foreign-keys-locked table)
                       for (child . constraint) = entry
                       for oid = (pg-class-oid child)
                       when (cond
                              ((not indexes) (not (find oid tables :key #'pg-class-oid)))
                              ((not (find (pg-foreign-key-referenced-index-oid constraint)
                                          indexes :key #'pg-index-oid)) nil)
                              ((and attnum (eql oid (pg-class-oid table)))
                               (surviving-self-reference-p constraint table attnum))
                              (t t))
                         collect entry))))

(defun stage-dependent-foreign-key-drops (transaction dependents cascade-p &optional descriptor)
  "Remove each dependent constraint from its current owning descriptor.
DESCRIPTOR holds unpublished changes from the current ALTER TABLE action."
  (when dependents
    (unless cascade-p
      (destructuring-bind (child . constraint) (first dependents)
        (ereport "2BP01" "foreign key ~s on table ~s depends on the object being dropped"
                 (pg-foreign-key-name constraint) (pg-class-name child))))
    (when *applying-transaction-ddl*
      (ereport "0A000" "cannot cascade foreign keys during logical apply"))
    (admit-staged-foreign-key-ddl transaction)
    (let ((by-child (make-hash-table))
          (order nil))
      (loop for (child . constraint) in dependents
            for oid = (pg-class-oid child)
            do (unless (gethash oid by-child) (push oid order))
               (push (pg-foreign-key-oid constraint) (gethash oid by-child)))
      (dolist (oid (nreverse order))
        (let* ((local-p (and descriptor (eql oid (pg-class-oid descriptor))))
               (current (if local-p descriptor (find-table-by-oid oid)))
               (removed (gethash oid by-child)))
          (unless (and current (transaction-held-relation-lock-p (pg-class-relfilenode current) *backend*))
            (ereport "40001" "foreign key dependencies changed while acquiring relation locks"))
          (check-dml-target-idle current)
          (let ((replacement (copy-pg-class current)))
            (setf (pg-class-foreign-keys replacement)
                  (remove-if (lambda (key) (member (pg-foreign-key-oid key) removed))
                             (pg-class-foreign-keys current)))
            (if local-p
                (setf descriptor replacement)
                (catalog-transaction-stage transaction :table (pg-class-name current) replacement)))))))
  descriptor)
