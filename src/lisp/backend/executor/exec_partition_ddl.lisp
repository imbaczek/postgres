;;;; exec_partition_ddl.lisp -- Transaction-private range partition DDL.

(in-package #:pg)

(defun admit-partition-ddl (transaction)
  "Partition hierarchy changes require the native catalog WAL contract.
The logical schema format cannot represent the relationship."
  (check-partition-publications (catalog-transaction-database transaction))
  (when (or *applying-transaction-ddl* (catalog-transaction-capture-ddl-p transaction))
    (ereport "0A000" "partition DDL is unsupported during logical replication")))

(defun cook-range-endpoint (expression type typmod)
  "Convert a literal to the key's internal type once, in the creating session.
Only literal casts are supported. Never run user code under a catalog lock."
  (when (member expression '(:minvalue :maxvalue))
    (return-from cook-range-endpoint expression))
  (let* ((cast (and (consp expression) (eq (first expression) :cast)))
         (literal (if cast (second expression) expression))
         (target (if cast (third expression) type))
         (value (and (consp literal) (second literal))))
    (when (and (consp literal) (eq (first literal) :bool))
      (ereport "42804" "partition bound has the wrong type"))
    (unless (and (consp literal) (eq (first literal) :const))
      (ereport "0A000" "partition bounds must be constants"))
    (when (eq value +null+)
      (ereport "42P17" "cannot specify NULL in range bound"))
    (unless (or (and (eq type :int8) (member target '(:int2 :int4 :int8)))
                (and (member type '(:timestamp :timestamptz))
                     (member target '(:date :timestamp :timestamptz))))
      (ereport "42804" "partition bound has the wrong type"))
    (let* ((source (cond ((stringp value) :text)
                         ((and (integerp value) (eq type :int8)) :int8)
                         (t (ereport "42804" "partition bound has the wrong type"))))
           (datum (sql-cast-value value source target (if cast (fourth expression) typmod))))
      (if cast (sql-cast-value datum target type typmod) datum))))

(defun make-child-bound (parent child endpoints)
  (let* ((descriptor (pg-class-partitioning parent))
         (type (partition-descriptor-type descriptor))
         (attnum (partition-descriptor-attnum descriptor))
         (typmod (pg-column-typmod (aref (pg-class-columns parent) (1- attnum)))))
    (make-partition-bound :parent-oid (pg-class-oid parent)
                          :attnum attnum
                          :oid (pg-class-oid child) :name (pg-class-name child)
                          :lower (cook-range-endpoint (first endpoints) type typmod)
                          :upper (cook-range-endpoint (second endpoints) type typmod))))

(defun require-range-parent (table)
  (when (pg-class-partition-bound table)
    (ereport "0A000" "subpartitioning is not supported"))
  (unless (pg-class-partitioning table)
    (ereport "42P17" "relation ~s is not partitioned" (pg-class-name table)))
  table)

(defun prepare-partition-index (parent index)
  "A parent index describes matching leaf indexes. A local unique index
can enforce the parent rule only when its keys determine the partition."
  (unless (index-covers-partition-key-p index (pg-class-partitioning parent))
    (ereport "0A000" "unique constraint on partitioned table must include all partitioning columns"))
  (setf (pg-index-partitioned-p index) t
        (pg-index-relfilenode index) nil)
  index)

(defun make-child-index (transaction child index)
  "Reserve a new index name and constraint identity in the transaction's namespace."
  (let ((database (catalog-transaction-database transaction))
        (name (pg-class-name child))
        (attnums (pg-index-columns index)))
    (flet ((used (db candidate)
             (or (staged-relation-name-in-use-p transaction candidate)
                 (and (pg-index-constraint-p index) (table-constraint-name-used-p child candidate db)))))
      (let* ((index-name (cond ((pg-index-primary-p index)
                                (generate-index-name database name "pkey" nil #'used))
                               ((pg-index-constraint-p index)
                                (generate-unique-index-name database name child attnums nil #'used))
                               (t (generate-index-name database name
                                                       (format nil "~{~a~^_~}_idx" (pg-index-key-names index))
                                                       nil #'used))))
             (copy (make-index-object (allocate-oid) index-name child attnums
                                      :unique (pg-index-unique-p index)
                                      :primary (pg-index-primary-p index)
                                      :constraint (pg-index-constraint-p index)
                                      :nulls-not-distinct (pg-index-nulls-not-distinct-p index))))
        (setf (pg-index-parent-index-oid copy) (pg-index-oid index))
        copy))))

(defun stage-child-index (transaction child parent-index)
  (let ((index (with-write-catalog-locks (make-child-index transaction child parent-index))))
    (catalog-transaction-create-storage (pg-index-relfilenode index) :btree)
    (with-write-catalog-locks
      (setf (pg-index-valid-p index) t)
      (catalog-transaction-stage transaction :index (pg-index-name index) index))))

(defun inherited-partition-table (transaction name parent options)
  "Copy the parent's cooked defaults and constraints, assigning fresh
constraint identities. A leaf has its own row type, heap and TOAST."
  (let* ((database (catalog-transaction-database transaction))
         (child (make-table-definition database name nil options))
         (columns (catalog-mutation-copy-columns (pg-class-columns parent))))
    (setf (pg-class-columns child) columns
          (pg-class-checks child) (copy-tree (pg-class-checks parent)))
    (dolist (check (pg-class-checks child))
      (setf (getf check :oid) (allocate-oid)))
    (loop for column across columns
          for constraint = (pg-column-not-null-constraint column)
          when constraint
            do (setf (pg-column-not-null-constraint column)
                     (list :oid (allocate-oid) :name (getf constraint :name))))
    child))

(defun current-range-parent (parent)
  "Refresh a captured descriptor after waiting for the parent gate.
A sibling creation can replace the catalog object with the same OID.
A new relation with the same name must never inherit the request."
  (let ((current (lookup-table-by-name (pg-class-name parent))))
    (unless (and current (eql (pg-class-oid current) (pg-class-oid parent)))
      (missing-sql-relation (pg-class-name parent)))
    (require-range-parent current)))

(defun stage-create-partition (transaction parent name endpoints &optional options)
  "Create an empty leaf and update the routing descriptor in the same XID.
Wait for relation users before taking the catalog mutexes."
  (acquire-transaction-relation-locks (list (table-admission-node parent)))
  (multiple-value-bind (child indexes)
      (with-write-catalog-locks
        (setf parent (current-range-parent parent))
        (check-truncate-table-not-in-use parent)
        (admit-staged-catalog-change transaction)
        (admit-partition-ddl transaction)
        (when (staged-relation-name-in-use-p transaction name)
          (ereport "42P07" "relation ~s already exists" name))
        (stage-catalog-row-array-displacement transaction name)
        (let* ((table (inherited-partition-table transaction name parent options))
               (bound (make-child-bound parent table endpoints)))
          (values (stage-partition-membership transaction parent table bound)
                  (table-indexes parent))))
    (catalog-transaction-create-storage (pg-class-relfilenode child) :heap)
    (create-table-toast-storage child t)
    (dolist (index indexes)
      (stage-child-index transaction child index))
    child))

(defun exec-create-partition (stream ast)
  (let* ((transaction (begin-catalog-ddl))
         (name (getf ast :name))
         (parent (with-write-lock
                   (unless (and (getf ast :if-not-exists) (staged-relation-name-in-use-p transaction name))
                     (require-range-parent (resolve-table-or-error (getf ast :partition-of) t))))))
    (if parent
        (stage-create-partition transaction parent name (getf ast :partition-bound)
                                (getf ast :autovacuum-options))
        (send-notice stream (format nil "relation ~s already exists, skipping" name) "NOTICE" "42P07")))
  (send-command-complete stream "CREATE TABLE"))
