;;;; exec_table_stage.lisp -- Staged table and index DDL and column rewrites.

(in-package #:pg)

(defun exec-stage-create-table (stream ast)
  "Create table metadata and storage without publishing either before COMMIT."
  (when (getf ast :partition-of)
    (return-from exec-stage-create-table (exec-create-partition stream ast)))
  (let* ((name (getf ast :name))
         (columns (getf ast :columns))
         (constraints (getf ast :constraints))
         (foreign-keys (remove-if-not (lambda (constraint) (eq :foreign-key (getf constraint :kind))) constraints))
         (transaction (begin-catalog-ddl))
         (class nil)
         (sequence-dependencies nil))
    (with-write-catalog-locks
      (reject-logical-transaction-ddl-private-table name)
      (unless (staged-relation-name-in-use-p transaction name)
        (admit-staged-catalog-change transaction)
        (when (and foreign-keys (or *applying-transaction-ddl* (catalog-transaction-capture-ddl-p transaction)))
          (ereport "0A000" "foreign key DDL is unsupported during logical capture"))
        (let ((names (mapcar (lambda (column) (getf column :name)) columns)))
          (unless (= (length names) (length (remove-duplicates names :test #'string=)))
            (ereport "42701" "column specified more than once")))
        (stage-catalog-row-array-displacement transaction name)
        (setf class (make-table-definition (catalog-transaction-database transaction) name columns
                                           (getf ast :autovacuum-options)
                                           (table-not-null-reserved-names columns constraints)))
        (when (getf ast :partition-key)
          (admit-partition-ddl transaction)
          (when (or foreign-keys (getf ast :autovacuum-options))
            (ereport "0A000" "partitioned foreign keys and parent storage options are not supported"))
          (make-range-parent class (getf ast :partition-key)))
        (install-table-expressions class columns constraints)
        (setf sequence-dependencies
              (nth-value 1 (catalog-transaction-stage transaction :table name class)))))
    (cond (class
           (unless (pg-class-partitioning class)
             (catalog-transaction-create-storage (pg-class-relfilenode class) :heap)
             (create-table-toast-storage class t))
           (when (or (some (lambda (column) (or (getf column :primary) (getf column :unique))) columns)
                     (some (lambda (constraint) (not (eq :check (getf constraint :kind)))) constraints))
             (stage-new-table-constraint-indexes transaction class columns constraints))
           (when foreign-keys
             (stage-new-table-foreign-keys transaction class foreign-keys))
           (when *applying-transaction-ddl*
             (retain-logical-table-sequence-dependencies transaction name sequence-dependencies))
           (capture-staged-transaction-ddl (transaction)
             (unless *applying-transaction-ddl*
               (retain-logical-table-sequence-dependencies transaction name sequence-dependencies))
             (with-write-lock (first (parse-statements (catalog-table-definition-sql class))))))
          ((getf ast :if-not-exists)
           (send-notice stream (format nil "relation ~s already exists, skipping" name) "NOTICE" "42P07"))
          (t (ereport "42P07" "relation ~s already exists" name)))
    (send-command-complete stream "CREATE TABLE")))

(defun make-added-column (definition attnum)
  "Cook the insert default and freeze its assignment value for older tuples."
  (let ((column (make-pg-column :name (getf definition :name)
                                :type (getf definition :type)
                                :typmod (getf definition :typmod)
                                :collation-oid (column-definition-collation-oid definition)
                                :attnum attnum))
        (raw-default (getf definition :default-expression)))
    (when raw-default
      (let* ((cooked (cook-column-default raw-default column))
             (folded (fold-column-default cooked)))
        (unless (member (first folded) '(:const :bool :scalar-array-const))
          (ereport "0A000" "ADD COLUMN requires a default that folds to an immutable constant"))
        (setf (pg-column-default-expression column) cooked
              (pg-column-default-sql column)
              (canonical-stored-expression cooked (getf definition :default-sql) raw-default nil)
              (pg-column-missing-value column) (second folded))))
    column))

(defun admit-staged-column-evolution (transaction)
  (admit-staged-catalog-change transaction)
  (when (catalog-transaction-capture-ddl-p transaction)
    (ereport "0A000" "column evolution cannot be applied by the current logical replication protocol")))

(defun prepare-staged-column-addition (transaction table ast)
  "Build a detached descriptor whose existing column slots keep their identities."
  (let* ((definition (getf ast :column-definition))
         (name (getf definition :name))
         (columns (pg-class-columns table)))
    (check-table-column-name name)
    (when (find name columns :key #'pg-column-name :test #'string=)
      (if (getf ast :column-if-not-exists)
          (return-from prepare-staged-column-addition nil)
          (ereport "42701" "column ~s already exists" name)))
    (when (or (getf ast :column-keys) (getf definition :checks))
      (ereport "0A000" "ADD COLUMN does not support key or CHECK constraints"))
    (admit-staged-column-evolution transaction)
    (let* ((replacement (copy-pg-class table))
           (attnum (1+ (length columns)))
           (column (make-added-column definition attnum))
           (required-p (getf definition :notnull)))
      (setf (pg-class-columns replacement) (concatenate 'vector columns (vector column)))
      (when required-p
        (catalog-set-column-not-null replacement column t (getf definition :notnull-name) nil nil))
      ;; Existing tuples lack this attribute and read its immutable missing value.
      (values replacement
              (and required-p (eq +null+ (pg-column-missing-value column)) attnum)))))

(defun stored-expression-references-attnum-p (expression attnum)
  "Find a cooked column reference for this table's physical attribute number."
  (and (consp expression)
       (or (and (eq (first expression) :col) (eql (second expression) attnum))
           (stored-expression-references-attnum-p (car expression) attnum)
           (stored-expression-references-attnum-p (cdr expression) attnum))))

(defmacro with-copied-column-descriptor ((replacement column) table original &body body)
  "Run BODY with one detached column installed in its original physical slot."
  (let ((columns (gensym "COLUMNS-")))
    `(let* ((,replacement (copy-pg-class ,table))
            (,columns (copy-seq (pg-class-columns ,replacement)))
            (,column (copy-pg-column ,original)))
       (setf (aref ,columns (1- (pg-column-attnum ,column))) ,column
             (pg-class-columns ,replacement) ,columns)
       ,@body)))

(defun prepare-staged-column-rename (transaction table ast)
  "Rename the catalog slot and refresh any CHECK definition that names it."
  (let ((original (resolve-column-or-error table (getf ast :column)))
        (new-name (getf ast :new-name)))
    (check-table-column-name new-name)
    (when (find-column table new-name)
      (ereport "42701" "column ~s already exists" new-name))
    (when (catalog-explicit-publication-table-p (catalog-transaction-database transaction) table)
      (ereport "0A000" "RENAME COLUMN cannot yet update explicit publication metadata"))
    (admit-staged-column-evolution transaction)
    (with-copied-column-descriptor (replacement column) table original
      (setf (pg-column-name column) new-name
            (pg-class-checks replacement)
            (loop for check in (pg-class-checks table)
                  for expression = (getf check :expression)
                  collect (if (stored-expression-references-attnum-p expression (pg-column-attnum column))
                              (let ((copy (copy-list check)))
                                (setf (getf copy :sql)
                                      (catalog-canonical-expression-sql expression replacement))
                                copy)
                              check)))
      replacement)))

(defun prepare-staged-column-not-null (transaction table ast)
  "Return a replacement descriptor and the attribute that needs validation."
  (let* ((name (getf ast :column))
         (original (resolve-column-or-error table name))
         (required-p (eq (getf ast :action) :set-not-null))
         (constraint-name (getf ast :constraint-name)))
    (let ((attnum (pg-column-attnum original)))
      (when (and required-p constraint-name (pg-column-notnull original)
                 (not (equal constraint-name (getf (pg-column-not-null-constraint original) :name))))
        (ereport "55000" "cannot create not-null constraint ~s on column ~s of table ~s"
                 constraint-name name (pg-class-name table)))
      (when (eql required-p (pg-column-notnull original))
        (return-from prepare-staged-column-not-null nil))
      (when (and (not required-p)
                 (some (lambda (index)
                         (and (pg-index-primary-p index)
                              (member attnum (pg-index-columns index))))
                       (table-indexes table)))
        (ereport "42P16" "column ~s is in a primary key" name))
      (admit-staged-column-evolution transaction)
      (with-copied-column-descriptor (replacement column) table original
        (catalog-set-column-not-null replacement column required-p constraint-name nil nil)
        (values replacement (and required-p attnum))))))

(defun reject-drop-column-publication-dependency (transaction table column cascade-p)
  "Reject referenced publication filters until they can join catalog staging."
  (let ((database (catalog-transaction-database transaction)))
    (loop for publication being the hash-values of (catalog-transaction-publications transaction database)
          do (dolist (entry (pg-publication-tables publication))
               (let ((filter (getf entry :filter)))
                 (when (and filter (equal (getf entry :name) (pg-class-name table))
                            (stored-expression-references-attnum-p
                             (analyze-expr filter table) (pg-column-attnum column)))
                   (if cascade-p
                       (catalog-transaction-remove-publication-member
                        transaction publication (pg-class-name table))
                       (ereport "2BP01" "publication ~s depends on column ~s"
                                (pg-publication-name publication) (pg-column-name column)))))))))

(defun indexes-dependent-on-column (table attnum)
  "Identify the indexes automatically removed with this attribute."
  (remove-if-not (lambda (index)
                   (member attnum (index-build-input-columns index)))
                 (table-indexes table)))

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

(defun prepare-staged-column-drop (transaction table ast)
  "Keep the physical layout and retire the dropped attribute's owned dependencies."
  (let* ((name (getf ast :column))
         (original (find-column table name)))
    (unless original
      (if (getf ast :column-if-exists)
          (return-from prepare-staged-column-drop nil)
          (ereport "42703" "column ~s does not exist" name)))
    (admit-staged-column-evolution transaction)
    (when (logical-capture-xid-needed-p (backend-xid *backend*))
      (ereport "0A000" "DROP COLUMN requires a logical protocol that can project dropped attributes"))
    (reject-drop-column-publication-dependency transaction table original (getf ast :cascade))
    (let* ((attnum (pg-column-attnum original))
           (indexes (indexes-dependent-on-column table attnum))
           (cascade-p (getf ast :cascade)))
      (setf table (stage-routine-column-drop-dependencies transaction table original cascade-p indexes))
      (stage-dependent-view-drops transaction (list table) cascade-p attnum)
      (setf table (stage-dependent-foreign-key-drops
                   transaction (drop-target-foreign-keys (list table) indexes attnum) cascade-p table))
      (dolist (index indexes)
        (stage-dependent-view-drops transaction (list index) cascade-p)
        (catalog-transaction-stage transaction :index (pg-index-name index) nil))
      (with-copied-column-descriptor (replacement column) table original
        (setf (pg-column-name column) (format nil "........pg.dropped.~d........" attnum)
              (pg-column-dropped-p column) t
              (pg-column-notnull column) nil
              (pg-column-not-null-constraint column) nil
              (pg-column-default-expression column) nil
              (pg-column-default-sql column) nil
              (pg-column-default-sequence-name column) nil
              (pg-column-missing-value column) +null+
              (pg-class-statistics replacement) nil
              (pg-class-foreign-keys replacement)
              (remove-if (lambda (constraint) (member attnum (pg-foreign-key-columns constraint)))
                         (pg-class-foreign-keys table))
              (pg-class-checks replacement)
              (remove-if (lambda (check)
                           (stored-expression-references-attnum-p (getf check :expression) attnum))
                         (pg-class-checks table)))
        replacement))))

(defun table-alteration-action-pass (action)
  "Use PostgreSQL's ALTER TABLE catalog pass order for column actions."
  (case (getf action :action)
    ((:drop-column :drop-not-null :drop-default) 0)
    (:add-column 1)
    (:set-not-null 2)
    (:set-default 3)
    ((:set-autovacuum-options :reset-autovacuum-options) 4)
    (otherwise
     (ereport "0A000" "unsupported action in a multi-action ALTER TABLE"))))

(defun prepare-staged-column-default (transaction table ast)
  "Change the insert default without changing the missing datum for existing tuples."
  (let ((original (resolve-column-or-error table (getf ast :column))))
    (admit-staged-column-evolution transaction)
    (when (and (eq (getf ast :action) :drop-default)
               (not (or (pg-column-default-expression original)
                        (pg-column-default-sequence-name original))))
      (return-from prepare-staged-column-default nil))
    (with-copied-column-descriptor (replacement column) table original
      (let* ((raw (getf ast :expression))
             (cooked (when raw (cook-column-default raw column))))
        (setf (pg-column-default-expression column) cooked
              (pg-column-default-sequence-name column) nil
              (pg-column-default-sql column)
              (when cooked (canonical-stored-expression cooked (getf ast :sql) raw nil))))
      replacement)))

(defun autovacuum-option-action-p (action)
  (member (getf action :action) '(:set-autovacuum-options :reset-autovacuum-options)))

(defun prepare-staged-autovacuum-options (transaction table ast)
  "Change maintenance policy in a detached descriptor without replacing storage."
  (when (and (getf ast :invalid-toast-option) (pg-class-toast table))
    (ereport "22023" "unrecognized table parameter toast.~a" (getf ast :invalid-toast-option)))
  (unless (getf ast :autovacuum-options)
    (return-from prepare-staged-autovacuum-options table))
  (admit-staged-catalog-change transaction)
  (reject-logical-transaction-ddl-private-table (pg-class-name table))
  (let* ((replacement (copy-pg-class table))
         (options (copy-list (pg-class-autovacuum-options table)))
         (requested (getf ast :autovacuum-options)))
    (if (eq (getf ast :action) :reset-autovacuum-options)
        (dolist (key requested) (remf options key))
        (loop for (key value) on requested by #'cddr do (setf (getf options key) value)))
    (setf (pg-class-autovacuum-options replacement) options)
    replacement))

(defun prepare-staged-not-null-constraint-change (transaction table ast)
  (let* ((name (getf ast :constraint-name))
         (column (find-not-null-constraint-column table name)))
    (unless column
      (ereport "42704" "constraint ~s of relation ~s does not exist"
               name (pg-class-name table)))
    (if (eq :drop-constraint (getf ast :action))
        (prepare-staged-column-not-null
         transaction table (list :action :drop-not-null :column (pg-column-name column)))
        (let ((new-name (getf ast :new-name)))
          (when (table-constraint-name-used-p table new-name nil)
            (ereport "42710" "constraint ~s for relation ~s already exists"
                     new-name (pg-class-name table)))
          (admit-staged-column-evolution transaction)
          (with-copied-column-descriptor (replacement copy) table column
            (let ((identity (copy-list (pg-column-not-null-constraint copy))))
              (setf (getf identity :name) new-name
                    (pg-column-not-null-constraint copy) identity))
            replacement)))))

(defun prepare-staged-foreign-key-rename (transaction table constraint new-name)
  "Rename a foreign key in the private catalog without replacing its enforcing hooks."
  (when (table-constraint-name-used-p table new-name nil)
    (ereport "42710" "constraint ~s for relation ~s already exists"
             new-name (pg-class-name table)))
  (admit-staged-foreign-key-ddl transaction)
  (let ((replacement (copy-pg-class table))
        (renamed (copy-pg-foreign-key constraint)))
    (setf (pg-foreign-key-name renamed) new-name
          (pg-class-foreign-keys replacement)
          (substitute renamed constraint (pg-class-foreign-keys table)))
    replacement))

(defun prepare-staged-table-actions (transaction table actions)
  "Apply catalog passes to a detached descriptor and collect final scan requirements.
Classify the result as reloptions only when every effective edit permits reuse."
  (let ((descriptor table)
        (metadata-change :reloptions)
        (validate nil)
        (skipped nil))
    (dolist (ast actions)
      (multiple-value-bind (replacement attnum)
          (case (getf ast :action)
            (:add-column (prepare-staged-column-addition transaction descriptor ast))
            (:drop-column (prepare-staged-column-drop transaction descriptor ast))
            (:rename-column (prepare-staged-column-rename transaction descriptor ast))
            (:rename-constraint
             (let ((foreign-key (find (getf ast :constraint-name) (pg-class-foreign-keys descriptor)
                                      :key #'pg-foreign-key-name :test #'string=)))
               (if foreign-key
                   (prepare-staged-foreign-key-rename transaction descriptor foreign-key
                                                      (getf ast :new-name))
                   (prepare-staged-not-null-constraint-change transaction descriptor ast))))
            (:drop-constraint
             (prepare-staged-not-null-constraint-change transaction descriptor ast))
            ((:set-not-null :drop-not-null)
             (prepare-staged-column-not-null transaction descriptor ast))
            ((:set-default :drop-default)
             (prepare-staged-column-default transaction descriptor ast))
            ((:set-autovacuum-options :reset-autovacuum-options)
             (prepare-staged-autovacuum-options transaction descriptor ast)))
        (when attnum (pushnew attnum validate))
        (cond (replacement
               (unless (or (eq replacement descriptor) (autovacuum-option-action-p ast))
                 (setf metadata-change nil))
               (setf descriptor replacement))
              ((eq :add-column (getf ast :action))
               (push (getf (getf ast :column-definition) :name) skipped)))))
    (unless (eq descriptor table)
      (setf (pg-class-definition-revision descriptor)
            (1+ (pg-class-definition-revision table))))
    (values descriptor (nreverse validate) (nreverse skipped) metadata-change)))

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

(defun prepare-column-type-rewrite (transaction source ast)
  "Reserve a descriptor and index definitions for the supported conversion matrix."
  (let* ((name (getf ast :column))
         (old (resolve-column-or-error source name))
         (target-type (getf ast :target-type))
         (attnum (pg-column-attnum old))
         (using (getf ast :using)))
    (unless (or (and (eq (pg-column-type old) :int4) (eq target-type :int8))
                (and (eq (pg-column-type old) :text) (eq target-type :int4) using))
      (ereport "0A000" "column type conversion is outside the supported matrix"))
    (when (or (pg-column-default-expression old) (pg-column-default-sequence-name old)
              (some (lambda (check)
                      (stored-expression-references-attnum-p (getf check :expression) attnum))
                    (pg-class-checks source)))
      (ereport "0A000" "ALTER TYPE cannot yet convert a dependent default or CHECK"))
    (when (routines-dependent-on-column (catalog-transaction-database transaction)
                                        (pg-class-oid source) attnum)
      (ereport "0A000" "cannot alter type of a column used by a function or procedure"))
    (reject-drop-column-publication-dependency transaction source old nil)
    (admit-staged-catalog-change transaction)
    (let* ((target (copy-pg-class source))
           (columns (map 'vector #'copy-pg-column (pg-class-columns source)))
           (column (aref columns (1- attnum)))
           (indexes (loop for index in (table-indexes source)
                          collect (let ((copy (copy-pg-index index)))
                                    (when (and (index-has-expressions-p index)
                                               (member attnum (pg-index-referenced-columns index)))
                                      (ereport "0A000" "ALTER TYPE cannot yet reanalyze a dependent index expression"))
                                    (setf (pg-index-relfilenode copy) (allocate-oid))
                                    copy))))
      (setf (pg-class-relfilenode target) (allocate-oid)
            (pg-class-toast target) nil
            (pg-class-statistics target) nil
            (pg-class-columns target) columns
            (pg-column-type column) target-type
            (pg-column-collation-oid column) nil
            (pg-column-typmod column) (getf ast :target-typmod)
            (pg-column-storage column) nil)
      (dolist (index indexes)
        (when (btree-index-p index)
          (setf (pg-index-leaf-format index) (index-leaf-format target (pg-index-columns index)
                                                                (pg-index-include-columns index))))
        (when (and (not (btree-index-p index)) (member attnum (pg-index-columns index)))
          (setf (pg-index-opclass index) (lossy-index-class (pg-index-method index) column (index-opclass-name index)))))
      (loop for copy across columns do (setf (pg-column-missing-value copy) +null+))
      (let ((raw (or using (list :column name))))
        (let ((expression (analyze-stored-expression raw :check source)))
          (validate-index-expression
           expression "ALTER TYPE USING" (constantly nil)
           :replay-sql-p (or *applying-transaction-ddl*
                             (catalog-transaction-capture-ddl-p transaction)))
          (values target indexes attnum (analyze-subquery-assignment expression column)
                  (mapcar #'index-build-routine-bindings indexes)))))))

(defun column-rewrite-text-reader (expression attnum)
  "Parse plain decimal bytes before allocating source strings, like Bind.
Only replace the column being rewritten. Other USING expressions can
observe the original text. Leave uncommon syntax and overflow to the
ordinary assignment so errors retain the complete original input."
  (let ((input (row-assignment-input expression))
        (target (expr-type expression)))
    (when (and (eq (first input) :col) (eql (second input) attnum)
               (member (expr-type input) '(:text :varchar))
               (member target '(:int2 :int4 :int8)))
      (lambda (slot bytes start end)
        (when (= slot (1- attnum))
          (sql-plain-decimal-integer bytes start end target))))))

(defun copy-column-type-rewrite-rows (source target attnum expression)
  "Convert visible rows in scan order into a fresh private heap.
Complete constraints and TOAST writes before evaluating the next row."
  (let* ((columns (pg-class-columns target))
         (width (length columns))
         (convert (bind-row-assignment expression))
         (reader (column-rewrite-text-reader expression attnum))
         (layout (cons (make-array width) (make-array width)))
         (toast (pg-class-toast target))
         (toast-locks (when toast (list (pg-toast-index-relfilenode toast))))
         (materialize-p (some (lambda (column)
                                (or (pg-column-dropped-p column)
                                    (heap-varlena-type-p (pg-column-type column))))
                              (pg-class-columns source)))
         (varlena-p (some (lambda (column) (heap-varlena-type-p (pg-column-type column))) columns))
         (xid (backend-xid *backend*))
         (cid (backend-command-id *backend*))
         (write-row (make-heap-batch-writer columns xid cid layout))
         (protection (statement-protection-snapshot))
         (bytes nil))
    (note-backend-command-id-used)
    (call-with-heap-rewrite-writer
     (pg-class-relfilenode target) xid
     (lambda (append-tuple)
       (heapam-scan
        (pg-class-relfilenode source) (pg-class-columns source) *current-snapshot*
        (lambda (values)
          (check-for-interrupts)
          (when materialize-p (materialize-select-row source values protection nil))
          (unless (and reader (integerp (aref values (1- attnum))))
            (setf (aref values (1- attnum)) (funcall convert values)))
          (check-not-null values columns)
          (check-table-constraints target values)
          (when varlena-p
            (with-btree-relation-locks (toast-locks)
              (with-write-lock
                (setf values (toast-externalize-tuple-unlocked toast values columns xid cid)))))
          (setf bytes (funcall write-row values bytes))
          (funcall append-tuple bytes))
        :row-buffer (make-array width) :inline-text-reader reader)))))

(defun exec-stage-column-type-rewrite (stream ast)
  "Drain users of the old storage and publish the replacement via catalog WAL."
  (let* ((transaction (begin-catalog-ddl))
         (reference (getf ast :table))
         (source (with-write-lock (lookup-sql-user-relation reference))))
    (cond
      (source
       (require-ordinary-table source "ALTER COLUMN TYPE")
       (acquire-transaction-relation-locks
        (with-write-lock
          (append (catalog-relation-storage-nodes source)
                  (mapcar #'pg-index-relfilenode (table-indexes source)))))
       (let ((attnum (pg-column-attnum (resolve-column-or-error source (getf ast :column)))))
         (when (or (some (lambda (constraint) (member attnum (pg-foreign-key-columns constraint)))
                         (pg-class-foreign-keys source))
                   (some (lambda (reference) (member attnum (pg-foreign-key-referenced-columns (cdr reference))))
                         (referencing-foreign-keys source)))
           (ereport "0A000" "ALTER TYPE cannot yet rewrite a foreign key column")))
       (multiple-value-bind (target indexes attnum expression index-routine-bindings)
           (with-write-catalog-locks
             (ensure-current-table source)
             (reject-logical-transaction-ddl-private-table (pg-class-name source))
             (check-no-pending-foreign-key-events source)
             (check-table-not-in-use source "ALTER TABLE")
             (stage-dependent-view-drops
              transaction (list source) nil
              (pg-column-attnum (resolve-column-or-error source (getf ast :column))))
             (prepare-column-type-rewrite transaction source ast))
         (catalog-transaction-create-storage (pg-class-relfilenode target) :heap
                                             :rewrite-from (pg-class-relfilenode source))
         (create-table-toast-storage target t)
         ;; An older active transaction can insert after the rewrite commits.
         (let ((horizon (oldest-xmin)))
           (setf (pg-class-relfrozenxid target) horizon)
           (when (pg-class-toast target)
             (setf (pg-toast-relfrozenxid (pg-class-toast target)) horizon)))
         (let ((*current-snapshot* (refresh-statement-snapshot)))
           (copy-column-type-rewrite-rows source target attnum expression)
           ;; Index validation must see the tuples written by this same command.
           (let ((*current-snapshot* (copy-snapshot *current-snapshot*)))
             (incf (snapshot-curcid *current-snapshot*))
             (dolist (index indexes)
               (catalog-transaction-create-storage (pg-index-relfilenode index) index)
               (let ((valid-p (pg-index-valid-p index)))
                 (build-index-entries index target :unique (and valid-p (pg-index-unique-p index))
                                                   :name (pg-index-name index))
                 (setf (pg-index-valid-p index) valid-p)))))
         (with-write-catalog-locks
           (ensure-current-table source)
           (catalog-transaction-stage transaction :table (pg-class-name source) target)
           (loop for index in indexes for bindings in index-routine-bindings
                 do (stage-built-index transaction index bindings)))
         (capture-staged-transaction-ddl (transaction)
           (list :type :alter-table :table (pg-class-name source) :action :alter-column-type
                 :column (getf ast :column) :target-type (getf ast :target-type)
                 :target-typmod (getf ast :target-typmod) :using (getf ast :using)))))
      ((getf ast :if-exists)
       (send-notice stream (format nil "relation ~s does not exist, skipping" reference)))
      (t (ereport "42P01" "relation ~s does not exist" reference))))
  (send-command-complete stream "ALTER TABLE"))

(defun staged-table-alteration-lock-nodes (transaction table actions)
  "Include tables whose expressions may be removed by a column cascade."
  (let ((nodes (list (pg-class-relfilenode table)))
        (database (catalog-transaction-database transaction))
        (oid (pg-class-oid table)))
    (when (find :drop-column actions :key (lambda (item) (getf item :action)))
      (setf nodes (nconc (mapcar #'pg-index-relfilenode (table-indexes table)) nodes)))
    (dolist (action actions)
      (when (and (eq (getf action :action) :drop-column) (getf action :cascade))
        (let ((column (find-column table (getf action :column))))
          (when column
            (let* ((attnum (pg-column-attnum column))
                   (roots (routines-dependent-on-column database oid attnum))
                   (indexes (indexes-dependent-on-column table attnum)))
              (dolist (entry (drop-target-foreign-keys (list table) indexes attnum))
                (pushnew (pg-class-relfilenode (car entry)) nodes))
              (multiple-value-bind (routines views dependencies dependent-indexes)
                  (plan-bound-column-cascade transaction table attnum roots indexes)
                (declare (ignore routines views))
                (setf nodes (nconc (cascade-index-relation-locks dependent-indexes) nodes))
                (dolist (entry dependencies)
                  (pushnew (pg-class-relfilenode (first entry)) nodes))))))))
    nodes))

(defun exec-stage-table-alteration (stream ast)
  "Retain relation admission through validation and descriptor publication."
  (when (eq (getf ast :action) :alter-column-type)
    (return-from exec-stage-table-alteration (exec-stage-column-type-rewrite stream ast)))
  (let* ((reference (getf ast :table))
         (actions (if (getf ast :actions)
                      (stable-sort (copy-list (getf ast :actions)) #'<
                                   :key #'table-alteration-action-pass)
                      (list ast)))
         (transaction (begin-catalog-ddl))
         (table (with-write-lock (lookup-sql-user-relation reference))))
    (cond
      (table
       (unless (every (lambda (action) (member (getf action :action)
                                               '(:set-autovacuum-options :reset-autovacuum-options)))
                      actions)
         (require-ordinary-table table "ALTER TABLE"))
       (acquire-transaction-relation-locks
        (with-write-lock (staged-table-alteration-lock-nodes transaction table actions)))
       (multiple-value-bind (descriptor validate skipped metadata-change)
           (with-write-catalog-locks
             (ensure-current-table table)
             (check-table-not-in-use table "ALTER TABLE")
             (unless (every (lambda (action) (eq :rename-constraint (getf action :action))) actions)
               (check-no-pending-foreign-key-events table :trigger-only-p t))
             (prepare-staged-table-actions transaction table actions))
         (unless (eq descriptor table)
           (when validate
             (let ((*current-snapshot* (refresh-statement-snapshot)))
               (check-not-null-existing descriptor validate nil)))
           (when (and (> (length (pg-class-columns descriptor)) (length (pg-class-columns table)))
                      (null (pg-class-toast descriptor)))
             (create-table-toast-storage descriptor t))
           (with-write-catalog-locks
             (ensure-current-table table)
             (catalog-transaction-stage transaction :table (pg-class-name table) descriptor
                                        :metadata-change metadata-change))
           (dolist (action actions)
             (when (and (getf action :autovacuum-options)
                        (autovacuum-option-action-p action))
               (capture-staged-transaction-ddl (transaction)
                 (list :type :alter-table :table (pg-class-name table)
                       :action (getf action :action)
                       :autovacuum-options (copy-list (getf action :autovacuum-options)))))))
         (dolist (name skipped)
           (send-notice stream (format nil "column ~s already exists, skipping" name)
                        "NOTICE" "42701"))))
      ((getf ast :if-exists)
       (send-notice stream (format nil "relation ~s does not exist, skipping" reference)))
      (t (ereport "42P01" "relation ~s does not exist" reference))))
  (send-command-complete stream "ALTER TABLE"))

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

(defun catalog-index-replay-ast (cooked-sql)
  "Build an effective CREATE INDEX from the canonical catalog definition."
  (let ((ast (first (parse-statements cooked-sql))))
    (remf ast :if-not-exists)
    ast))

(defun exec-stage-create-index (stream ast)
  "Build the index in private storage with retained relation admission."
  (let* ((transaction (begin-catalog-ddl))
         (table (with-write-lock (resolve-table-or-error (getf ast :table) t)))
         (family (when (pg-class-partitioning table) (lock-table-families (list table))))
         (name (getf ast :name))
         (index nil)
         (routine-bindings nil))
    (if family
        (progn
          (setf table (first family))
          (when (expression-index-definition-p ast)
            (ereport "0A000" "partitioned indexes require plain columns without a predicate")))
        (acquire-transaction-relation-locks (list (pg-class-relfilenode table))))
    (with-write-catalog-locks
      (setf table (admitted-partition-table table))
      (dolist (owner (or family (list table)))
        (check-table-not-in-use owner "CREATE INDEX")
        (check-no-pending-foreign-key-events owner :trigger-only-p t))
      (reject-logical-transaction-ddl-private-table (pg-class-name table))
      (let ((definition
              (if (expression-index-definition-p ast)
                  (make-analyzed-index-object nil name table ast)
                  (make-plain-index-definition table ast (resolve-attnums table (getf ast :columns))))))
        (unless (staged-relation-name-in-use-p transaction name)
          (admit-staged-catalog-change transaction)
          (setf index
                (assign-index-definition-identity definition (allocate-oid))
                routine-bindings (index-build-routine-bindings index)))))
    (cond ((and index family)
           (stage-partition-index transaction table (rest family) index))
          (index
           (with-fresh-command-snapshot (snapshot (backend-command-id *backend*))
             (stage-physical-index transaction table index t routine-bindings))
           (accept-relation-catalog-changes)
           (capture-staged-transaction-ddl (transaction)
             (catalog-index-replay-ast (catalog-standalone-index-definition-sql index table))))
          ((getf ast :if-not-exists)
           (send-notice stream (format nil "relation ~s already exists, skipping" name) "NOTICE" "42P07"))
          (t (ereport "42P07" "relation ~s already exists" name)))
    (send-command-complete stream "CREATE INDEX")))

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
