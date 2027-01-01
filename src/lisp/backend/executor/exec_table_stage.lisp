;;;; Stage column changes, storage options and table rewrites.

(in-package #:pg)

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
  "Order supported ALTER TABLE actions as in ATController, with drops first."
  (case (getf action :action)
    ((:drop-column :drop-constraint :drop-not-null :drop-default) 0)
    (:add-column 1)
    (:set-not-null 2)
    (:set-default 3)
    (:add-foreign-key 4)
    ((:set-autovacuum-options :reset-autovacuum-options) 5)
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

(defun foreign-key-drop-parent (constraint)
  "Resolve the current referenced table again after waiting for its storage gate."
  (or (find-table-by-oid (pg-foreign-key-referenced-table-oid constraint))
      (ereport "40001" "referenced table changed while dropping a foreign key")))

(defun prepare-staged-constraint-change (transaction table ast)
  "Check both trigger relations before retiring a foreign key. Its parent
needs the same gate as the child until commit, including for NOT VALID."
  (let* ((name (getf ast :constraint-name))
         (constraint (find-foreign-key-constraint table name)))
    (cond
      ((not constraint)
       (unless (and (getf ast :constraint-if-exists)
                    (not (table-constraint-name-used-p table name nil)))
         (prepare-staged-not-null-constraint-change transaction table ast)))
      ((eq (getf ast :action) :rename-constraint)
       (prepare-staged-foreign-key-rename transaction table constraint (getf ast :new-name)))
      (t
       (unless (eql (pg-class-oid table) (pg-foreign-key-referenced-table-oid constraint))
         (let ((parent (foreign-key-drop-parent constraint)))
           (unless (transaction-held-relation-lock-p (pg-class-relfilenode parent) *backend*)
             (ereport "40001" "referenced table changed while dropping a foreign key"))
           (check-table-not-in-use parent "ALTER TABLE")
           (check-no-pending-foreign-key-events parent :trigger-only-p t)
           (catalog-transaction-observe-table transaction parent)))
       (stage-dependent-foreign-key-drops transaction (list (cons table constraint)) t table)))))

(defun prepare-staged-table-actions (transaction table actions)
  "Apply catalog passes to a detached descriptor and collect final scan requirements.
Foreign keys and reloptions are installed on the admitted descriptor
unless another action changes the layout. Waiting writers recheck the
catalog generation before taking ownership, even for the first key."
  (let ((descriptor table)
        (metadata-change :reloptions)
        (validate nil)
        (foreign-keys nil)
        (skipped nil))
    (dolist (ast actions)
      (multiple-value-bind (replacement attnum foreign-key)
          (case (getf ast :action)
            (:add-column (prepare-staged-column-addition transaction descriptor ast))
            (:add-foreign-key (prepare-staged-foreign-key-addition transaction descriptor ast))
            (:drop-column (prepare-staged-column-drop transaction descriptor ast))
            (:rename-column (prepare-staged-column-rename transaction descriptor ast))
            ((:rename-constraint :drop-constraint)
             (prepare-staged-constraint-change transaction descriptor ast))
            ((:set-not-null :drop-not-null)
             (prepare-staged-column-not-null transaction descriptor ast))
            ((:set-default :drop-default)
             (prepare-staged-column-default transaction descriptor ast))
            ((:set-autovacuum-options :reset-autovacuum-options)
             (prepare-staged-autovacuum-options transaction descriptor ast)))
        (when attnum (pushnew attnum validate))
        (when foreign-key (push foreign-key foreign-keys))
        (cond (replacement
               (when (and metadata-change (not (eq replacement descriptor))
                          (not (autovacuum-option-action-p ast)))
                 (setf metadata-change
                       (and (member (getf ast :action) '(:drop-constraint :rename-constraint :add-foreign-key))
                            (not (eq (pg-class-foreign-keys descriptor) (pg-class-foreign-keys replacement)))
                            :foreign-key)))
               (setf descriptor replacement))
              ((member (getf ast :action) '(:add-column :drop-constraint))
               (push ast skipped)))))
    (unless (eq descriptor table)
      (setf (pg-class-definition-revision descriptor)
            (1+ (pg-class-definition-revision table))))
    (values descriptor (nreverse validate) (nreverse skipped) metadata-change (nreverse foreign-keys))))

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
          (when (pg-index-key-collations index)
            (let ((overrides (mapcar (lambda (key oid)
                                       (index-collation-override target key oid))
                                     (index-key-specifications index) (pg-index-key-collations index))))
              (setf (pg-index-key-collations index) (when (some #'identity overrides) overrides))))
          (setf (pg-index-leaf-format index) (index-leaf-format target (pg-index-columns index)
                                                                (pg-index-include-columns index))))
        (when (and (not (btree-index-p index)) (member attnum (pg-index-columns index)))
          (setf (pg-index-opclass index) (lossy-index-class (pg-index-method index) column (index-opclass-name index)))))
      (loop for copy across columns do (setf (pg-column-missing-value copy) +null+))
      (let ((raw (or using (list :column name))))
        (let ((expression (analyze-stored-expression raw :check source)))
          (validate-index-expression
           expression "ALTER TYPE USING" (constantly nil)
           :replay-sql-p (logical-ddl-active-p transaction))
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
         (layout (make-heap-layout-scratch width))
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
  "Include referenced trigger relations and tables affected by a column cascade."
  (let ((nodes (list (pg-class-relfilenode table)))
        (database (catalog-transaction-database transaction))
        (oid (pg-class-oid table)))
    (when (find :drop-column actions :key (lambda (item) (getf item :action)))
      (setf nodes (nconc (mapcar #'pg-index-relfilenode (table-indexes table)) nodes)))
    (dolist (action actions)
      (when (eq (getf action :action) :add-foreign-key)
        (let ((parent (resolve-table-or-error (getf (getf action :foreign-key) :referenced-table))))
          (require-ordinary-table parent "REFERENCES")
          (setf nodes (nconc (catalog-relation-storage-nodes parent)
                             (catalog-relation-storage-nodes table) nodes))))
      (when (eq (getf action :action) :drop-constraint)
        (let ((key (find-foreign-key-constraint table (getf action :constraint-name))))
          (when key
            (pushnew (pg-class-relfilenode (foreign-key-drop-parent key)) nodes))))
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

(defun lock-staged-table-alteration (transaction table actions)
  "Lock the known set together. DROP CONSTRAINT must use the child definition
after the wait, as in ATExecDropConstraint. ADD can install new keys on the
same descriptor. The child's gate now prevents further changes while taking
any additional parent gate. Never follow a namesake."
  (multiple-value-bind (nodes keys)
      (with-write-lock
        (values (staged-table-alteration-lock-nodes transaction table actions)
                (pg-class-foreign-keys table)))
    (acquire-transaction-relation-locks nodes)
    (when (find :drop-constraint actions :key (lambda (item) (getf item :action)))
      (let ((extra
              (with-write-lock
                (let ((current (lookup-table-by-name (pg-class-name table))))
                  (unless (and (eq table current) (eq keys (pg-class-foreign-keys table)))
                    (unless (and current (eql (pg-class-oid current) (pg-class-oid table))
                                 (eql (pg-class-relfilenode current) (pg-class-relfilenode table)))
                      (missing-sql-relation (pg-class-name table)))
                    (setf table (require-ordinary-table current "ALTER TABLE"))
                    (staged-table-alteration-lock-nodes transaction table actions))))))
        (when extra (acquire-transaction-relation-locks extra)))))
  table)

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
       (setf table (lock-staged-table-alteration transaction table actions))
       ;; A concurrent ADD can turn an unknown name into a CHECK or
       ;; index-backed constraint. Keep the table gate while changing route.
       (when (and (single-constraint-drop-p ast)
                  (not (staged-constraint-change-p ast)))
         (invoke-restart 'publish-constraint-drop))
       (multiple-value-bind (descriptor validate skipped metadata-change foreign-keys)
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
           (dolist (request foreign-keys)
             (apply #'validate-existing-foreign-key descriptor request))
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
         (dolist (action skipped)
           (if (eq (getf action :action) :drop-constraint)
               (send-notice stream (format nil "constraint ~s of relation ~s does not exist, skipping"
                                           (getf action :constraint-name) (pg-class-name table)))
               (send-notice stream (format nil "column ~s already exists, skipping"
                                           (getf (getf action :column-definition) :name))
                            "NOTICE" "42701")))))
      ((getf ast :if-exists)
       (send-notice stream (format nil "relation ~s does not exist, skipping" reference)))
      (t (ereport "42P01" "relation ~s does not exist" reference))))
  (send-command-complete stream "ALTER TABLE"))
