;;;; exec_partition_ddl.lisp -- Transaction-private range partition DDL.

(in-package #:pg)

(defun admit-partition-ddl (transaction)
  "Partition hierarchy changes require the native catalog WAL contract.
The logical schema format cannot represent the relationship."
  (check-partition-publications (catalog-transaction-database transaction))
  (reject-active-logical-subscriber (catalog-transaction-database transaction))
  (when (or *applying-transaction-ddl* (catalog-transaction-capture-ddl-p transaction))
    (ereport "0A000" "partition DDL is unsupported during logical replication")))

(defun check-partition-bound-literal (expression)
  "Check the raw tree before analysis. IMMUTABLE-LITERAL-EXPRESSION-P
needs analyzed input and admits functions. Range bounds support only
literal values, signs and built-in casts without catalog lookups."
  (flet ((unsupported () (ereport "0A000" "partition bounds must be constants")))
    (case (first expression)
      ((:const :numeric-literal :bool) t)
      (:cast
       (unless (member (third expression) '(:int2 :int4 :int8 :numeric :float4 :float8 :oid
                                            :date :timestamp :timestamptz :text :varchar :bool))
         (ereport "42804" "partition bound has the wrong type"))
       (check-partition-bound-literal (second expression)))
      (:unary
       (unless (member (second expression) '("+" "-") :test #'string=) (unsupported))
       (check-partition-bound-literal (third expression)))
      (otherwise (unsupported)))))

(defun cook-range-endpoint (expression column)
  "Apply the key column's assignment cast once, in the creating session.
PostgreSQL checks assignability before rejecting a NULL range datum."
  (when (member expression '(:minvalue :maxvalue))
    (return-from cook-range-endpoint expression))
  (check-partition-bound-literal expression)
  (let* ((assignment (analyze-subquery-assignment (analyze-expr expression nil) column))
         (datum (eval-subquery-assignment assignment #())))
    (when (eq datum +null+)
      (ereport "42P17" "cannot specify NULL in range bound"))
    datum))

(defun range-key-column (parent)
  (let ((attnum (partition-descriptor-attnum (pg-class-partitioning parent))))
    (aref (pg-class-columns parent) (1- attnum))))

(defun cook-range-endpoints (parent endpoints)
  "Convert SQL literals before taking the write and catalog mutexes.
The parent gate and CURRENT-RANGE-PARENT protect use of the resulting
datums. Maintenance already supplies internal endpoints."
  (let ((column (range-key-column parent)))
    (list (cook-range-endpoint (first endpoints) column)
          (cook-range-endpoint (second endpoints) column))))

(defun make-child-bound (parent child endpoints)
  (make-partition-bound :parent-oid (pg-class-oid parent)
                        :attnum (partition-descriptor-attnum (pg-class-partitioning parent))
                        :child-slots (partition-column-map parent child)
                        :oid (pg-class-oid child) :name (pg-class-name child)
                        :lower (first endpoints) :upper (second endpoints)))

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
        (attnums (partition-index-columns (pg-class-partition-bound child) index))
        (include (partition-index-columns (pg-class-partition-bound child) index (pg-index-include-columns index))))
    (flet ((used (db candidate)
             (or (staged-relation-name-in-use-p transaction candidate)
                 (and (pg-index-constraint-p index) (table-constraint-name-used-p child candidate db)))))
      (let* ((index-name (cond ((pg-index-primary-p index)
                                (generate-index-name database name "pkey" nil #'used))
                               ((pg-index-constraint-p index)
                                (generate-unique-index-name database name child (append attnums include) nil #'used))
                               (t (generate-index-name database name
                                                       (format nil "~{~a~^_~}_idx" (pg-index-key-names index))
                                                       nil #'used))))
             (copy (make-index-object (allocate-oid) index-name child attnums
                                      :include-columns include
                                      :method (pg-index-method index)
                                      :unique (pg-index-unique-p index)
                                      :primary (pg-index-primary-p index)
                                      :constraint (pg-index-constraint-p index)
                                      :nulls-not-distinct (pg-index-nulls-not-distinct-p index))))
        (setf (pg-index-parent-index-oid copy) (pg-index-oid index)
              (pg-index-opclass copy) (pg-index-opclass index)
              (pg-index-pages-per-range copy) (pg-index-pages-per-range index))
        copy))))

(defun stage-partition-index-link (transaction index parent-oid)
  "Change index membership without replacing the index, its constraint
or its physical file. Use NIL to make it an independent local index."
  (let ((copy (copy-pg-index index)))
    (setf (pg-index-parent-index-oid copy) parent-oid)
    (catalog-transaction-stage transaction :index (pg-index-name index) copy)))

(defun stage-partition-index-has-children (transaction parent-index)
  "Persist this index's own relhassubclass history when its first child links."
  (let ((current (catalog-transaction-find-by-oid
                  transaction :index (pg-index-oid parent-index))))
    (unless (pg-index-partition-has-children-hint current)
      (let ((copy (copy-pg-index current)))
        (setf (pg-index-partition-has-children-hint copy) t)
        (catalog-transaction-stage transaction :index (pg-index-name copy) copy)))))

(defun stage-child-index (transaction child parent-index &optional populated-p)
  "Attach an equivalent local B-tree or build the missing one in private
storage. Only a newly created partition can skip the heap scan."
  (let ((index
          (with-write-catalog-locks
            (stage-partition-index-has-children transaction parent-index)
            (when populated-p
              (let* ((local (table-indexes child))
                     (matching (find-if
                                (lambda (item)
                                  (and (not (pg-index-parent-index-oid item))
                                       (matching-partition-index-p parent-index item
                                                                   (pg-class-partition-bound child))))
                                local)))
                (when matching
                  (return-from stage-child-index
                    (stage-partition-index-link transaction matching (pg-index-oid parent-index))))
                (when (and (pg-index-primary-p parent-index) (some #'pg-index-primary-p local))
                  (ereport "42P16" "multiple primary keys for table ~s are not allowed" (pg-class-name child)))))
            (make-child-index transaction child parent-index))))
    (stage-physical-index transaction child index populated-p)))

(defun stage-partition-index (transaction parent children index)
  "Stage a complete hierarchy under the owning tables' grants. No other
backend can use the parent index until every child link is valid."
  (with-write-catalog-locks
    (admit-partition-ddl transaction)
    (unless (pg-index-partitioned-p index) (prepare-partition-index parent index))
    (setf (pg-index-valid-p index) t)
    (catalog-transaction-stage transaction :index (pg-index-name index) index))
  (with-fresh-command-snapshot (snapshot (backend-command-id *backend*))
    (dolist (child children)
      (check-dml-target-idle child)
      (stage-child-index transaction child index t)))
  (accept-relation-catalog-changes))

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
    (require-range-parent current)
    (unless (eq current parent)
      (let ((old (range-key-column parent)) (new (range-key-column current)))
        (unless (and (= (pg-column-attnum old) (pg-column-attnum new))
                     (eq (pg-column-type old) (pg-column-type new))
                     (= (pg-column-typmod old) (pg-column-typmod new)))
          (ereport "40001" "partition key changed during admission"))))
    current))

(defun stage-create-partition (transaction parent name endpoints &key options)
  "Create an empty leaf and update the routing descriptor in the same XID.
Wait for relation users before taking the catalog mutexes."
  (acquire-transaction-relation-locks (partition-ddl-nodes parent))
  (multiple-value-bind (child indexes)
      (with-write-catalog-locks
        (setf parent (current-range-parent parent))
        (check-dml-target-idle parent)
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

(defun resolve-partition-creation-parent (transaction name ast)
  "Match CREATE's error order before converting bound literals. IF NOT EXISTS
can skip parent lookup. Otherwise a missing parent wins over a duplicate name.
Staging checks the name again after waiting for the relation gate."
  (with-write-lock
    (let ((exists (staged-relation-name-in-use-p transaction name)))
      (unless (and exists (getf ast :if-not-exists))
        (let ((parent (resolve-table-or-error (getf ast :partition-of) t)))
          (when exists (ereport "42P07" "relation ~s already exists" name))
          (require-range-parent parent))))))

(defun exec-create-partition (stream ast)
  (let* ((transaction (begin-catalog-ddl))
         (name (getf ast :name))
         (parent (resolve-partition-creation-parent transaction name ast)))
    (if parent
        (stage-create-partition transaction parent name
                                (cook-range-endpoints parent (getf ast :partition-bound))
                                :options (getf ast :autovacuum-options))
        (send-notice stream (format nil "relation ~s already exists, skipping" name) "NOTICE" "42P07")))
  (send-command-complete stream "CREATE TABLE"))

(defun check-partition-inheritance (parent child)
  "Match inherited checks by name and deparsed definition, as in
MergeConstraintsIntoExisting. Attribute numbers can differ. The
column map checks types and required NOT NULL constraints separately."
  (dolist (check (pg-class-checks parent))
    (let* ((name (getf check :name))
           (local (find name (pg-class-checks child) :test #'string= :key (lambda (item) (getf item :name)))))
      (unless (and local
                   (string= (catalog-canonical-expression-sql (getf check :expression) parent)
                            (catalog-canonical-expression-sql (getf local :expression) child)))
        (ereport "42804" "child table ~s lacks a matching constraint ~s" (pg-class-name child) name))
      (when (and (getf check :validated) (not (getf local :validated)))
        (ereport "42P17" "constraint ~s of child table ~s is not valid" name (pg-class-name child))))))

(defun check-partition-attachment (transaction parent child)
  "Reject configurations whose dependencies cannot be inherited."
  (when (pg-class-partition-bound child)
    (ereport "42809" "~s is already a partition" (pg-class-name child)))
  (when (or (pg-class-foreign-keys child) (referencing-foreign-keys-locked child))
    (ereport "0A000" "attaching a table with foreign key dependencies is not supported"))
  (when (catalog-explicit-publication-table-p (catalog-transaction-database transaction) child)
    (ereport "0A000" "attaching a published table is not supported"))
  (check-partition-inheritance parent child))

(defun validate-attached-partition (child snapshot)
  "Check every visible key, including NULL, after older writers drain.
Reuse the scalar scan reader for the mapped key. Only an out-of-range
key reaches the error callback, so validation needs neither tuple
identities nor expanded rows. Keep a bounded fallback for other layouts."
  (let* ((bound (pg-class-partition-bound child))
         (slot (1- (partition-child-attnum bound (partition-bound-attnum bound))))
         (columns (pg-class-columns child))
         (node (pg-class-relfilenode child)))
    (flet ((invalid ()
             (ereport "23514" "partition constraint of relation ~s is violated by some row" (pg-class-name child))))
      (multiple-value-bind (reader fallback) (make-scalar-page-reader child slot snapshot)
        (if reader
            (heapam-scan
             node columns snapshot
             (lambda (block offnum) (declare (ignore block offnum)) (invalid))
             :tid-only-p t
             :raw-filter (lambda (page start limit infomask)
                           (check-for-interrupts)
                           (multiple-value-bind (value handled) (funcall reader page start limit infomask)
                             (not (partition-contains-p bound (if handled value (funcall fallback page start limit)))))))
            (heapam-scan node columns snapshot
                         (lambda (row)
                           (check-for-interrupts)
                           (unless (partition-contains-p bound (aref row slot)) (invalid)))
                         :row-buffer (make-array (length columns)) :decode-through slot))))))

(defun stage-detach-partition (transaction parent child)
  "Remove membership and index links in the same private catalog.
An independent table keeps every constraint, B-tree and stored row."
  (let ((bound (pg-class-partition-bound child)))
    (unless (and bound (eql (partition-bound-parent-oid bound) (pg-class-oid parent)))
      (ereport "42P01" "relation ~s is not a partition of relation ~s"
               (pg-class-name child) (pg-class-name parent))))
  (setf (pg-class-partition-autoanalyze-pending-p
         (stage-partition-membership transaction parent child nil)) nil)
  (dolist (index (table-indexes child))
    (when (pg-index-parent-index-oid index)
      (stage-partition-index-link transaction index nil))))

(defun change-partition-membership (transaction parent child endpoints)
  "Attach an existing heap to PARENT, or detach it for NIL endpoints.
Keep the candidate exclusive through commit. Resolve both identities
after the wait. An older transaction snapshot can miss rows committed
during the wait, so validation and index builds use a fresh snapshot.
Membership and index changes remain private until the transaction commits."
  (when (eql (pg-class-oid parent) (pg-class-oid child))
    (ereport "42P07" "circular inheritance not allowed"))
  (when (pg-class-partitioning child)
    (ereport "0A000" "subpartitioning is not supported"))
  (acquire-transaction-relation-locks
   (cons (table-admission-node child) (partition-ddl-nodes parent endpoints)))
  (multiple-value-bind (member indexes)
      (with-write-catalog-locks
        (setf parent (current-range-parent parent))
        (let ((after (lookup-table-by-name (pg-class-name child))))
          (unless (and after (eql (pg-class-oid child) (pg-class-oid after))
                       (eql (pg-class-relfilenode child) (pg-class-relfilenode after)))
            (ereport "40001" "partition candidate ~s changed during admission" (pg-class-name child)))
          (setf child after))
        (check-dml-target-idle parent)
        (check-dml-target-idle child)
        (admit-staged-catalog-change transaction)
        (admit-partition-ddl transaction)
        (unless endpoints
          (return-from change-partition-membership (stage-detach-partition transaction parent child)))
        (check-partition-attachment transaction parent child)
        (values (stage-partition-membership transaction parent child (make-child-bound parent child endpoints))
                (table-indexes parent)))
    (with-fresh-command-snapshot (snapshot (backend-command-id *backend*))
      (dolist (index indexes)
        (stage-child-index transaction member index t))
      (validate-attached-partition member snapshot))))

(defun stage-renamed-partition-bound (transaction parent bound name)
  "Keep the fast name lookup consistent with the leaf's durable OID."
  (let* ((ranges (partition-descriptor-ranges (pg-class-partitioning parent)))
         (renamed (make-partition-bound :parent-oid (partition-bound-parent-oid bound)
                                        :attnum (partition-bound-attnum bound)
                                        :oid (partition-bound-oid bound) :name name
                                        :lower (partition-bound-lower bound)
                                        :upper (partition-bound-upper bound)
                                        :child-slots (partition-bound-child-slots bound))))
    (stage-partition-ranges transaction parent
                            (substitute renamed (partition-bound-oid bound) ranges :key #'partition-bound-oid))
    renamed))

(defun stage-table-rename (transaction table new-name)
  "A parent rename invalidates work using the old name. A leaf rename
changes the parent's bound lookup and the leaf's own copy together."
  (let ((current (first (lock-table-families (list table) :include-parents t))))
    (with-write-catalog-locks
      (ensure-current-table current)
      (check-dml-target-idle current)
      (admit-staged-catalog-change transaction)
      (when (or (catalog-transaction-capture-ddl-p transaction)
                (catalog-explicit-publication-table-p (catalog-transaction-database transaction) current))
        (ereport "0A000" "table rename is unsupported during logical replication"))
      (let* ((descriptor (pg-class-partitioning current))
             (parent (partition-parent-table current))
             (copy (if descriptor
                       (partition-parent-with-ranges current (partition-descriptor-ranges descriptor))
                       (copy-pg-class current))))
        (when parent
          (check-dml-target-idle parent)
          (setf (pg-class-partition-bound copy)
                (stage-renamed-partition-bound transaction parent (pg-class-partition-bound current) new-name)))
        (setf (pg-class-name copy) new-name)
        (catalog-transaction-rename transaction :table (pg-class-name current) new-name copy)))))

(defun stage-partition-index-rename (transaction table index new-name)
  "A linked index keeps its relation, constraint, and parent OIDs."
  (let ((current (first (lock-table-families (list table) :include-parents t))))
    (with-write-catalog-locks
      (ensure-current-table current)
      (setf index (refresh-index-ddl-target (pg-index-name index) index))
      (unless (eql (pg-class-oid current) (pg-index-table-oid index))
        (ereport "40001" "index owner changed while waiting for lock"))
      (when (and (pg-index-constraint-p index) (table-constraint-name-used-p current new-name nil))
        (ereport "42710" "constraint ~s already exists" new-name))
      (check-dml-target-idle current)
      (admit-staged-catalog-change transaction)
      (admit-partition-ddl transaction)
      (let ((copy (copy-pg-index index)))
        (setf (pg-index-name copy) new-name)
        (catalog-transaction-rename transaction :index (pg-index-name index) new-name copy)))))

(defun exec-partition-index-rename (stream ast &optional captured)
  (let ((transaction (begin-catalog-ddl)))
    (multiple-value-bind (index table)
        (with-write-lock
          (let* ((name (getf ast :name))
                 (index (or captured (lookup-index name) (ereport "42704" "index ~s does not exist" name))))
            (values index (find-table-by-oid (pg-index-table-oid index)))))
      (stage-partition-index-rename transaction table index (getf ast :new-name))))
  (send-command-complete stream "ALTER INDEX"))

(defun stage-primary-not-null (transaction table attnums &optional parent)
  "Check only newly required columns. Map the parent's attnums and
constraint names when recursing into existing partitions."
  (let* ((bound (and parent (pg-class-partition-bound table)))
         (columns (pg-class-columns table))
         (pending (loop for attnum in attnums
                        for local = (if bound (partition-child-attnum bound attnum) attnum)
                        unless (pg-column-notnull (aref columns (1- local)))
                          collect (cons local attnum))))
    (unless pending (return-from stage-primary-not-null table))
    (unless (pg-class-partitioning table)
      (check-not-null-existing table (mapcar #'car pending) nil))
    (with-write-catalog-locks
      (let ((copy (copy-pg-class table)))
        (setf (pg-class-columns copy) (catalog-mutation-copy-columns columns))
        (loop for (local . attnum) in pending
              for column = (aref (pg-class-columns copy) (1- local))
              for inherited = (and parent (aref (pg-class-columns parent) (1- attnum)))
              do (catalog-set-column-not-null
                  copy column t (and inherited (getf (pg-column-not-null-constraint inherited) :name)) nil nil))
        (catalog-transaction-stage transaction :table (pg-class-name table) copy)))))

(defun partition-constraint-index (transaction table ast)
  "Reserve the root identity before building any physical indexes."
  (let* ((primary (eq (getf ast :action) :add-primary-key))
         (attnums (resolve-attnums table (getf ast :columns)))
         (include (resolve-attnums table (getf ast :include)))
         (name (getf ast :constraint-name))
         (database (catalog-transaction-database transaction))
         (target (pg-class-name table)))
    (check-distinct-constraint-columns table attnums primary)
    (check-index-definition table attnums)
    (when (and primary (some #'pg-index-primary-p (table-indexes table)))
      (ereport "42P16" "multiple primary keys for table ~s are not allowed" target))
    (flet ((used (database candidate)
             (declare (ignore database))
             (or (staged-relation-name-in-use-p transaction candidate)
                 (table-constraint-name-used-p table candidate nil))))
      (cond ((null name)
             (setf name (if primary
                            (generate-index-name database target "pkey" nil #'used)
                            (generate-unique-index-name database target table (append attnums include) nil #'used))))
            ((staged-relation-name-in-use-p transaction name)
             (ereport "42P07" "relation ~s already exists" name))
            ((table-constraint-name-used-p table name nil)
             (ereport "42710" "constraint ~s for table ~s already exists" name target))))
    (let ((index (make-index-object (allocate-oid) name table attnums
                                    :unique t :primary primary :constraint t :include-columns include
                                    :nulls-not-distinct (getf ast :nulls-not-distinct))))
      (when (pg-class-partitioning table) (prepare-partition-index table index))
      index)))

(defun stage-partition-constraint (transaction table ast)
  "ALTER TABLE ADD PRIMARY KEY or UNIQUE on a parent or a single leaf."
  (when (getf ast :using-index)
    (ereport "0A000" "USING INDEX is not supported on a partition hierarchy"))
  (let* ((members (lock-table-families (list table)))
         (root (first members))
         (children (rest members))
         (index
           (with-write-catalog-locks
             (dolist (member members)
               (check-table-not-in-use member "ALTER TABLE"))
             (admit-staged-catalog-change transaction)
             (admit-partition-ddl transaction)
             (partition-constraint-index transaction root ast))))
    (with-fresh-command-snapshot (snapshot (backend-command-id *backend*))
      (when (pg-index-primary-p index)
        (let ((attnums (pg-index-columns index)))
          (setf root (stage-primary-not-null transaction root attnums)
                children (mapcar (lambda (child) (stage-primary-not-null transaction child attnums root)) children))))
      (if (pg-class-partitioning root)
          (stage-partition-index transaction root children index)
          (stage-physical-index transaction root index t)))))

(defun alter-partition-constraint (transaction stream table ast captured)
  "Only the owner of the parent constraint may drop an inherited index."
  (let* ((name (getf ast :constraint-name))
         (index (with-write-lock
                  (let ((index (if captured (refresh-index-ddl-target name captured) (lookup-index name))))
                    (when (and index (pg-index-constraint-p index)
                               (eql (pg-class-oid table) (pg-index-table-oid index)))
                      index)))))
    (cond (index
           (cond ((eq :rename-constraint (getf ast :action))
                  (stage-partition-index-rename transaction table index (getf ast :new-name)))
                 (t (stage-index-drops transaction (list index) nil index))))
          ((with-write-lock (table-constraint-name-used-p table name nil))
           (ereport "0A000" "cannot change an inherited CHECK or NOT NULL constraint"))
          ((getf ast :constraint-if-exists)
           (send-notice stream (format nil "constraint ~s does not exist, skipping" name)))
          (t (ereport "42704" "constraint ~s of relation ~s does not exist" name (pg-class-name table))))))

(defun exec-partition-alter (stream ast &optional captured index)
  (let* ((transaction (begin-catalog-ddl))
         (reference (getf ast :table))
         (parent (or captured (with-write-lock (lookup-sql-user-relation reference t)))))
    (cond ((and parent (eq (getf ast :action) :rename-table))
           (stage-table-rename transaction parent (getf ast :new-name)))
          ((and parent (member (getf ast :action) '(:add-primary-key :add-unique)))
           (stage-partition-constraint transaction parent ast))
          ((and parent (member (getf ast :action) '(:drop-constraint :rename-constraint)))
           (alter-partition-constraint transaction stream parent ast index))
          (parent
           (unless (pg-class-partitioning parent)
             (ereport "42809" "relation ~s is not partitioned" (pg-class-name parent)))
           ;; ATTACH transforms bounds before resolving the proposed child.
           (let* ((raw (getf ast :partition-bound))
                  (endpoints (when raw (cook-range-endpoints parent raw)))
                  (child (with-write-lock (resolve-table-or-error (getf ast :partition) t))))
             (change-partition-membership transaction parent child endpoints)))
          ((getf ast :if-exists)
           (send-notice stream (format nil "relation ~s does not exist, skipping" reference)))
          (t (missing-sql-relation reference))))
  (send-command-complete stream "ALTER TABLE"))
