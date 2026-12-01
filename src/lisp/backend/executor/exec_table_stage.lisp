;;;; exec_table_stage.lisp -- Staged table and index DDL and column rewrites.

(in-package #:pg)

(defun exec-stage-create-table (stream ast)
  "Create table metadata and storage without publishing either before COMMIT."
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
        (setf class (make-table-definition (catalog-transaction-database transaction) name columns))
        (install-table-expressions class columns constraints)
        (setf sequence-dependencies
              (nth-value 1 (catalog-transaction-stage transaction :table name class)))))
    (cond (class
           (catalog-transaction-create-storage (pg-class-relfilenode class) :heap)
           (create-table-toast-storage class t)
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
    (when (find name columns :key #'pg-column-name :test #'string=)
      (if (getf ast :column-if-not-exists)
          (return-from prepare-staged-column-addition nil)
          (ereport "42701" "column ~s already exists" name)))
    (when (or (getf ast :column-keys) (getf definition :checks)
              (getf definition :notnull))
      (ereport "0A000" "ADD COLUMN currently requires a nullable column without constraints"))
    (admit-staged-column-evolution transaction)
    (let ((replacement (copy-pg-class table)))
      (setf (pg-class-columns replacement)
            (concatenate 'vector columns
                         (vector (make-added-column definition (1+ (length columns))))))
      replacement)))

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
         (required-p (eq (getf ast :action) :set-not-null)))
    (let ((attnum (pg-column-attnum original)))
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
        (setf (pg-column-notnull column) required-p)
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
    (let ((attnum (pg-column-attnum original)))
      (stage-dependent-view-drops transaction (list table) (getf ast :cascade) attnum)
      (dolist (index (table-indexes table))
        (when (member attnum (or (pg-index-referenced-columns index) (pg-index-columns index)))
          (loop for (child . constraint) in (referencing-foreign-keys-locked table)
                when (and (eql (pg-index-oid index) (pg-foreign-key-referenced-index-oid constraint))
                          (not (and (eql (pg-class-oid child) (pg-class-oid table))
                                    (member attnum (pg-foreign-key-columns constraint)))))
                  do (ereport "2BP01" "foreign key ~s on table ~s depends on column ~s"
                              (pg-foreign-key-name constraint) (pg-class-name child) name))
          (stage-dependent-view-drops transaction (list index) (getf ast :cascade))
          (catalog-transaction-stage transaction :index (pg-index-name index) nil)))
      (with-copied-column-descriptor (replacement column) table original
        (setf (pg-column-name column) (format nil "........pg.dropped.~d........" attnum)
              (pg-column-dropped-p column) t
              (pg-column-notnull column) nil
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

(defun column-evolution-action-pass (action)
  "Use PostgreSQL's ALTER TABLE catalog pass order for column actions."
  (case (getf action :action)
    ((:drop-column :drop-not-null :drop-default) 0)
    (:add-column 1)
    (:set-not-null 2)
    (:set-default 3)
    (otherwise
     (ereport "0A000" "unsupported action in a multi-action column ALTER TABLE"))))

(defun prepare-staged-column-default (transaction table ast)
  "Change the insert default without changing the missing datum for existing tuples."
  (let ((original (resolve-column-or-error table (getf ast :column))))
    (admit-staged-column-evolution transaction)
    (with-copied-column-descriptor (replacement column) table original
      (let* ((raw (getf ast :expression))
             (cooked (when raw (cook-column-default raw column))))
        (setf (pg-column-default-expression column) cooked
              (pg-column-default-sequence-name column) nil
              (pg-column-default-sql column)
              (when cooked (canonical-stored-expression cooked (getf ast :sql) raw nil))))
      replacement)))

(defun prepare-staged-column-actions (transaction table actions)
  "Apply catalog passes to a detached descriptor and collect final scan requirements."
  (let ((descriptor table)
        (validate nil)
        (skipped nil))
    (dolist (ast actions)
      (multiple-value-bind (replacement attnum)
          (case (getf ast :action)
            (:add-column (prepare-staged-column-addition transaction descriptor ast))
            (:drop-column (prepare-staged-column-drop transaction descriptor ast))
            (:rename-column (prepare-staged-column-rename transaction descriptor ast))
            ((:set-not-null :drop-not-null)
             (prepare-staged-column-not-null transaction descriptor ast))
            ((:set-default :drop-default)
             (prepare-staged-column-default transaction descriptor ast)))
        (when attnum (pushnew attnum validate))
        (cond (replacement (setf descriptor replacement))
              ((eq :add-column (getf ast :action))
               (push (getf (getf ast :column-definition) :name) skipped)))))
    (values descriptor (nreverse validate) (nreverse skipped))))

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
            (pg-column-typmod column) (getf ast :target-typmod)
            (pg-column-storage column) nil)
      (loop for copy across columns do (setf (pg-column-missing-value copy) +null+))
      (let ((raw (or using (list :column name))))
        (validate-stored-expression raw :check source)
        (let ((expression (analyze-expr raw source)))
          (validate-index-expression
           expression "ALTER TYPE USING" (constantly nil)
           :replay-sql-p (or *applying-transaction-ddl*
                             (catalog-transaction-capture-ddl-p transaction)))
          (values target indexes attnum (analyze-subquery-assignment expression column)))))))

(defun copy-column-type-rewrite-rows (source target attnum expression)
  "Convert visible rows into the transaction's replacement heap and TOAST."
  (let* ((columns (pg-class-columns target))
         (toast (pg-class-toast target))
         (xid (backend-xid *backend*))
         (cid (backend-command-id *backend*))
         (protection (statement-protection-snapshot)))
    (note-backend-command-id-used)
    (do-table-tuples (tuple source)
      (let ((values (htup-values (materialize-select-tuple source tuple protection))))
        (setf (aref values (1- attnum)) (eval-subquery-assignment expression values))
        (check-not-null values columns)
        (check-table-constraints target values)
        (with-btree-relation-locks ((when toast (list (pg-toast-index-relfilenode toast))))
          (with-write-lock
            (heapam-insert
             (pg-class-relfilenode target) columns
             (toast-externalize-tuple-unlocked toast values columns xid cid) xid cid)))))))

(defun exec-stage-column-type-rewrite (stream ast)
  "Drain users of the old storage and publish the replacement via catalog WAL."
  (let* ((transaction (begin-catalog-ddl))
         (reference (getf ast :table))
         (source (with-write-lock (lookup-sql-user-relation reference))))
    (cond
      (source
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
       (multiple-value-bind (target indexes attnum expression)
           (with-write-catalog-locks
             (ensure-current-table source)
             (reject-logical-transaction-ddl-private-table (pg-class-name source))
             (check-no-pending-foreign-key-events source)
             (check-truncate-table-not-in-use source)
             (stage-dependent-view-drops
              transaction (list source) nil
              (pg-column-attnum (resolve-column-or-error source (getf ast :column))))
             (prepare-column-type-rewrite transaction source ast))
         (catalog-transaction-create-storage (pg-class-relfilenode target) :heap)
         (create-table-toast-storage target t)
         ;; Every replacement heap and TOAST tuple carries this transaction's XID.
         (let ((xid (backend-xid *backend*)))
           (setf (pg-class-relfrozenxid target) xid)
           (when (pg-class-toast target)
             (setf (pg-toast-relfrozenxid (pg-class-toast target)) xid)))
         (let ((*current-snapshot* (refresh-statement-snapshot)))
           (copy-column-type-rewrite-rows source target attnum expression)
           ;; Index validation must see the tuples written by this same command.
           (let ((*current-snapshot* (copy-snapshot *current-snapshot*)))
             (incf (snapshot-curcid *current-snapshot*))
             (dolist (index indexes)
               (catalog-transaction-create-storage (pg-index-relfilenode index) :btree)
               (let ((valid-p (pg-index-valid-p index)))
                 (build-index-entries index target :unique (and valid-p (pg-index-unique-p index))
                                                   :name (pg-index-name index))
                 (setf (pg-index-valid-p index) valid-p)))))
         (with-write-catalog-locks
           (ensure-current-table source)
           (catalog-transaction-stage transaction :table (pg-class-name source) target)
           (dolist (index indexes)
             (catalog-transaction-stage transaction :index (pg-index-name index) index)))
         (capture-staged-transaction-ddl (transaction)
           (list :type :alter-table :table (pg-class-name source) :action :alter-column-type
                 :column (getf ast :column) :target-type (getf ast :target-type)
                 :target-typmod (getf ast :target-typmod) :using (getf ast :using)))))
      ((getf ast :if-exists)
       (send-notice stream (format nil "relation ~s does not exist, skipping" reference)))
      (t (ereport "42P01" "relation ~s does not exist" reference))))
  (send-command-complete stream "ALTER TABLE"))

(defun exec-stage-column-evolution (stream ast)
  "Retain relation admission through validation and descriptor publication."
  (when (eq (getf ast :action) :alter-column-type)
    (return-from exec-stage-column-evolution (exec-stage-column-type-rewrite stream ast)))
  (let* ((reference (getf ast :table))
         (actions (if (getf ast :actions)
                      (stable-sort (copy-list (getf ast :actions)) #'<
                                   :key #'column-evolution-action-pass)
                      (list ast)))
         (transaction (begin-catalog-ddl))
         (table (with-write-lock (lookup-sql-user-relation reference))))
    (cond
      (table
       (acquire-transaction-relation-locks
        (with-write-lock
          (cons (pg-class-relfilenode table)
                (when (find :drop-column actions :key (lambda (item) (getf item :action)))
                  (mapcar #'pg-index-relfilenode (table-indexes table))))))
       (multiple-value-bind (descriptor validate skipped)
           (with-write-catalog-locks
             (ensure-current-table table)
             (check-truncate-table-not-in-use table)
             (prepare-staged-column-actions transaction table actions))
         (unless (eq descriptor table)
           (when validate
             (let ((*current-snapshot* (refresh-statement-snapshot)))
               (check-not-null-existing descriptor validate nil)))
           (when (and (> (length (pg-class-columns descriptor)) (length (pg-class-columns table)))
                      (null (pg-class-toast descriptor)))
             (create-table-toast-storage descriptor t))
           (with-write-catalog-locks
             (ensure-current-table table)
             (catalog-transaction-stage transaction :table (pg-class-name table) descriptor)))
         (dolist (name skipped)
           (send-notice stream (format nil "column ~s already exists, skipping" name)
                        "NOTICE" "42701"))))
      ((getf ast :if-exists)
       (send-notice stream (format nil "relation ~s does not exist, skipping" reference)))
      (t (ereport "42P01" "relation ~s does not exist" reference))))
  (send-command-complete stream "ALTER TABLE"))

(defun exec-stage-drop-table (stream ast)
  "Stage all drops after retaining the heap and dependent storage gates."
  (let* ((transaction (begin-catalog-ddl))
         (database (catalog-transaction-database transaction))
         (targets (with-write-lock
                    (loop for reference in (remove-duplicates (getf ast :names) :test #'equal :from-end t)
                          for table = (lookup-sql-user-relation reference)
                          collect (cons reference table)))))
    (dolist (target targets)
      (unless (or (cdr target) (getf ast :if-exists))
        (ereport "42P01" "table ~s does not exist" (car target))))
    (let ((tables (remove nil (mapcar #'cdr targets))))
      (acquire-transaction-relation-locks
       (with-write-lock
         (loop for table in tables
               append (append (catalog-relation-storage-nodes table)
                              (mapcar #'pg-index-relfilenode (table-indexes table))))))
      (with-write-catalog-locks
        (dolist (table tables)
          (ensure-current-table table)
          (reject-logical-transaction-ddl-private-table (pg-class-name table))
          (check-truncate-table-not-in-use table)

          (loop for (child . constraint) in (referencing-foreign-keys-locked table)
                unless (find (pg-class-oid child) tables :key #'pg-class-oid)
                  do (ereport "2BP01" "foreign key ~s on table ~s depends on table ~s"
                              (pg-foreign-key-name constraint) (pg-class-name child) (pg-class-name table)))
          (when (catalog-explicit-publication-table-p database table)
            (ereport "0A000" "transactional DROP TABLE does not yet support explicit publication membership")))
        (when tables
          (admit-staged-catalog-change transaction)
          (stage-dependent-view-drops
           transaction (append tables (loop for table in tables append (table-indexes table)))
           (getf ast :cascade)))
        (dolist (table tables)
          (catalog-transaction-stage transaction :table (pg-class-name table) nil)))
      (when tables
        (capture-staged-transaction-ddl (transaction)
          (list :type :drop-table :names (mapcar #'pg-class-name tables)))))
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
  "Build an ordinary index in private storage with retained relation admission."
  (let* ((transaction (begin-catalog-ddl))
         (table (with-write-lock (resolve-table-or-error (getf ast :table))))
         (name (getf ast :name))
         (unique (getf ast :unique))
         (index nil))
    (acquire-transaction-relation-locks (list (pg-class-relfilenode table)))
    (with-write-catalog-locks
      (ensure-current-table table)
      (reject-logical-transaction-ddl-private-table (pg-class-name table))
      (let* ((expression-p (expression-index-definition-p ast))
             (definition (when expression-p (make-analyzed-index-object nil name table ast)))
             (attnums (unless expression-p (resolve-attnums table (getf ast :columns)))))
        (unless expression-p (check-index-definition table attnums))
        (unless (staged-relation-name-in-use-p transaction name)
          (admit-staged-catalog-change transaction)
          (setf index
                (reserve-index-definition-identity
                 (or definition
                     (make-index-object nil name table attnums :unique unique
                                                               :nulls-not-distinct (getf ast :nulls-not-distinct))))))))
    (cond (index
           (let ((*current-snapshot* (refresh-statement-snapshot)))
             (catalog-transaction-create-storage (pg-index-relfilenode index) :btree)
             (build-index-entries index table :unique unique :name name))
           (with-write-catalog-locks
             (catalog-transaction-stage transaction :index name index))
           (capture-staged-transaction-ddl (transaction)
             (catalog-index-replay-ast (catalog-standalone-index-definition-sql index table))))
          ((getf ast :if-not-exists)
           (send-notice stream (format nil "relation ~s already exists, skipping" name) "NOTICE" "42P07"))
          (t (ereport "42P07" "relation ~s already exists" name)))
    (send-command-complete stream "CREATE INDEX")))

(defun exec-stage-drop-index (stream ast)
  "Retain admission while staging a drop of index metadata and storage."
  (let* ((transaction (begin-catalog-ddl))
         (entries (with-write-lock
                    (loop for name in (remove-duplicates (getf ast :names) :test #'equal :from-end t)
                          collect (cons name (lookup-index name))))))
    (dolist (entry entries)
      (unless (or (cdr entry) (getf ast :if-exists))
        (ereport "42704" "index ~s does not exist" (car entry))))
    (acquire-transaction-relation-locks
     (with-write-lock (drop-index-relation-lock-set entries #'find-table-by-oid)))
    (with-write-catalog-locks
      (loop for (name . index) in entries
            when index
              do (refresh-index-ddl-target name index)
                 (when (pg-index-constraint-owned-p index)
                   (ereport "2BP01" "cannot drop index ~s because a table constraint requires it" name))
                 (let ((table (find-table-by-oid (pg-index-table-oid index))))
                   (reject-logical-transaction-ddl-private-table (pg-class-name table))
                   (check-truncate-table-not-in-use table)
                   (loop for (child . constraint) in (referencing-foreign-keys-locked table)
                         when (eql (pg-index-oid index) (pg-foreign-key-referenced-index-oid constraint))
                           do (ereport "2BP01" "foreign key ~s on table ~s depends on index ~s"
                                       (pg-foreign-key-name constraint) (pg-class-name child) name))))
      (let ((indexes (remove nil (mapcar #'cdr entries))))
        (when indexes
          (admit-staged-catalog-change transaction)
          (stage-dependent-view-drops transaction indexes (getf ast :cascade))))
      (loop for (nil . index) in entries
            when index do (catalog-transaction-stage transaction :index (pg-index-name index) nil)))
    (when (some #'cdr entries)
      (capture-staged-transaction-ddl (transaction)
        (list :type :drop-index :names (loop for (nil . index) in entries
                                             when index collect (pg-index-name index)))))
    (loop for (name . index) in entries
          unless index do (send-notice stream (format nil "index ~s does not exist, skipping" name))))
  (send-command-complete stream "DROP INDEX"))
