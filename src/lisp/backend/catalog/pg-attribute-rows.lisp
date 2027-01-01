;;;; Attribute definitions, defaults and expression display.

(in-package #:pg)

(defun sql-attribute-default-rows ()
  "Snapshot defaults from the relation definitions visible to this transaction."
  (with-write-lock
    (let ((rows nil))
      (catalog-map-visible-relations
       (lambda (name table)
         (declare (ignore name))
         (loop for column across (pg-class-columns table)
               unless (pg-column-dropped-p column)
                 do (let ((default (catalog-column-default-display-sql column)))
                      (when default
                        (push (vector (pg-class-oid table) (pg-column-attnum column) default) rows)))))
       (current-database) :table)
      rows)))

(defun sql-publication-filter-display (entry table)
  (let ((filter (getf entry :filter)))
    (if filter
        (catalog-display-expression-sql filter table nil)
        +null+)))

(defun sql-index-predicate-display (index &optional table)
  "Render the stored predicate against the transaction-visible table columns.
Ordinary indexes have no predicate and need no table lookup."
  (let* ((predicate (pg-index-predicate index))
         (owner (and predicate (or table (find-table-by-oid (pg-index-table-oid index))))))
    (if owner
        (catalog-canonical-expression-sql predicate owner)
        +null+)))

(defun sql-index-expressions (index table &optional display-p pretty)
  "Return the expression keys in indkey order, skipping attributes and INCLUDE.
Like indpred, indexprs stores canonical SQL in the native catalog projection.
pg_get_expr renders the matched trees with the requested display options."
  (let ((expressions
          (loop for key in (pg-index-expression-keys index)
                unless (integerp key)
                  collect (if display-p (catalog-display-expression-sql key table pretty)
                              (catalog-canonical-expression-sql key table)))))
    (if expressions (format nil "~{~a~^, ~}" expressions) +null+)))

(defun system-column-name-p (name)
  (member name '("ctid" "xmin" "xmax" "cmin" "cmax" "tableoid") :test #'string=))

(defun table-has-system-columns-p (table)
  "Catalog and user views lack system columns. Partitioned tables expose them through leaves."
  (let ((descriptor (sql-system-relation-definition (pg-class-oid table))))
    (if descriptor
        (char= (sql-system-relation-descriptor-kind descriptor) #\r)
        (or (pg-class-partitioning table)
            (plusp (or (pg-class-relfilenode table) 0))))))

(defun sql-get-serial-sequence (relation-name column-name)
  "Validate a named column for pg_get_serial_sequence.
The relation is parsed as identifiers even when it looks like an OID.
The column is literal. All currently admitted sequences are unowned:
a nextval default does not establish an AUTO or INTERNAL dependency."
  (let* ((parts (sql-qualified-name-parts relation-name))
         (reference
           (if (rest parts)
               (multiple-value-bind (name schemas) (sql-reg-routine-name parts)
                 (unless (sql-namespace-oid (first schemas))
                   (ereport "3F000" "schema ~s does not exist" (first schemas)))
                 (make-sql-relation-name :schema (first schemas) :name name))
               (first parts))))
    (with-write-lock-if-needed
      (multiple-value-bind (table other) (lookup-sql-relation reference)
        (unless (cond (table
                       (or (find-column table column-name)
                           (and (system-column-name-p column-name) (table-has-system-columns-p table))))
                      ((pg-sequence-p other)
                       (or (system-column-name-p column-name)
                           (find column-name +sequence-relation-columns+ :key #'pg-column-name :test #'string=)))
                      ((pg-index-p other) (member column-name (pg-index-key-names other) :test #'string=))
                      (t (missing-sql-relation reference)))
          (ereport "42703" "column ~s of relation ~s does not exist"
                   column-name (sql-relation-base-name reference)))
        +null+))))

(defun sql-get-catalog-expression (expression relation-oid &optional pretty)
  "Deparse captured RANGE bounds and supported stored catalog expressions."
  (with-write-lock
    (let ((bound (sql-partition-bound-decode expression)))
      (when bound
        (return-from sql-get-catalog-expression
          (if (or (zerop relation-oid)
                  (nth-value 2 (sql-relation-size-nodes relation-oid nil)))
              (sql-partition-bound-output bound)
              +null+))))
    (let ((table (find-table-by-oid relation-oid)))
      (cond
        ((or (sql-native-routine-catalog-body-p expression)
             (and (stringp expression) (eql (search "(:PG-LISP-SQL-BODY " expression) 0)))
         (ereport "22023" "input is a query, not an expression"))
        ((zerop relation-oid) (sql-routine-default-catalog-expression expression))
        ((null table) +null+)
        ((loop for column across (pg-class-columns table)
                 thereis (and (not (pg-column-dropped-p column))
                              (equal expression (catalog-column-default-display-sql column))))
         expression)
        ((loop for index in (table-indexes table)
               when (and (pg-index-predicate index) (equal expression (sql-index-predicate-display index table)))
                 return (catalog-display-expression-sql (pg-index-predicate index) table pretty)
               when (and (pg-index-expression-keys index) (equal expression (sql-index-expressions index table)))
                 return (sql-index-expressions index table t pretty)))
        ((loop for publication being the hash-values of (visible-publications)
               for entry = (publication-table-entry publication table)
                 thereis (and (getf entry :filter)
                              (equal expression (sql-publication-filter-display entry table))
                              (catalog-display-expression-sql (getf entry :filter) table pretty))))
        (t (ereport "0A000" "pg_get_expr only supports stored defaults, index expressions and predicates, publication filters and partition bounds"))))))

(defun sql-attribute-row (oid name type number typmod notnull &optional storage dropped-p missing-p has-default-p
                                                                (collation (sql-type-collation-oid type)) index-key-p domain-oid)
  (let ((type-oid (type-oid type)))
    (multiple-value-bind (key-oid key-length)
        (when index-key-p (sql-btree-key-storage-description type-oid))
      (vector oid name (if dropped-p 0 (or domain-oid key-oid type-oid)) number (if domain-oid -1 (or typmod -1)) notnull 0 dropped-p
              (char-code (or storage (sql-type-storage-code type))) missing-p has-default-p 0
              (if dropped-p 0 collation) 0 +null+
              (or key-length (sql-expression-type-length type))))))

(defun attribute-row-before-p (left right)
  (or (< (svref left 0) (svref right 0))
      (and (= (svref left 0) (svref right 0))
           (< (svref left 3) (svref right 3)))))

(defparameter +system-attribute-rows+
  (let ((rows nil))
    (dolist (entry +sql-system-relations+)
      (loop for (name type notnull number typmod) in (sql-system-relation-descriptor-fields entry)
            for collation = (sql-descriptor-column-collation entry type)
            for domain = (when (equal (sql-system-relation-descriptor-schema entry) "information_schema")
                           (first (information-field-domain type typmod)))
            do (push (sql-attribute-row
                      (sql-system-relation-descriptor-oid entry) name type number typmod notnull
                      nil nil nil nil collation nil domain)
                     rows)))
    (sort rows #'attribute-row-before-p))
  "Sorted templates for installed descriptors. Never cache user catalog
state. Give the executor its own vectors and list spine on every scan.")

(defun sql-attribute-rows (&optional relation-oid)
  "Expose original attribute numbers; virtual executor slots remain dense internally."
  (with-write-lock
    (let ((database (current-database))
          (tables (unless relation-oid (make-hash-table :test #'eql)))
          (rows nil))
      (when (and relation-oid (sql-system-relation-definition relation-oid))
        (return-from sql-attribute-rows
          (loop for row in +system-attribute-rows+
                when (= (svref row 0) relation-oid) collect (copy-seq row))))
      (catalog-map-visible-relations
       (lambda (name table)
         (declare (ignore name))
         ;; Index attributes below need the owning table's column descriptors.
         (when tables
           (setf (gethash (pg-class-oid table) tables) table))
         (when (or (not relation-oid) (= relation-oid (pg-class-oid table)))
           (loop for column across (pg-class-columns table)
                 do (push (sql-attribute-row
                           (pg-class-oid table) (pg-column-name column) (pg-column-type column)
                           (pg-column-attnum column) (pg-column-typmod column)
                           (pg-column-notnull column) (pg-column-effective-storage column)
                           (pg-column-dropped-p column)
                           (not (eq (pg-column-missing-value column) +null+))
                           (and (not (pg-column-dropped-p column))
                                (not (null (or (pg-column-default-sql column)
                                               (pg-column-default-sequence-name column)))))
                           (sql-column-collation-oid column)) rows)))
         (let ((toast (pg-class-toast table)))
           (when toast
             (dolist (relation (list (cons (pg-toast-oid toast) t)
                                     (cons (pg-toast-index-oid toast) nil)))
               (loop for (column type) in '(("chunk_id" :oid) ("chunk_seq" :int4) ("chunk_data" :bytea))
                     for number from 1
                     when (and (or (null relation-oid) (= relation-oid (car relation)))
                               (or (cdr relation) (< number 3)))
                       do (push (sql-attribute-row (car relation) column type number -1 nil #\p) rows))))))
       database :table)
      (catalog-map-visible-relations
       (lambda (name index)
         (declare (ignore name))
         (when (or (null relation-oid) (= relation-oid (pg-index-oid index)))
           (let ((table (if tables (gethash (pg-index-table-oid index) tables)
                            (find-table-by-oid (pg-index-table-oid index))))
                 (nkeys (length (index-key-specifications index))))
             (loop for key in (index-attribute-specifications index) for number from 1
                   for names = (pg-index-key-names index) then (cdr names)
                   for overrides = (pg-index-key-collations index) then (cdr overrides)
                   for collation = (if (<= number nkeys)
                                       (or (first overrides) (index-key-collation-oid table key))
                                       0)
                   for column = (when (integerp key) (aref (pg-class-columns table) (1- key)))
                   for storage = (and (eq :gin (pg-index-method index))
                                      (seventh (assoc (pg-index-opclass index) +lossy-index-classes+)))
                   do (push (if column
                                (sql-attribute-row (pg-index-oid index) (or (car names) (pg-column-name column))
                                                   (or storage (pg-column-type column))
                                                   number (if storage -1 (pg-column-typmod column))
                                                   nil (unless storage (pg-column-effective-storage column)) nil nil nil
                                                   collation
                                                   (<= number nkeys))
                                (sql-attribute-row (pg-index-oid index) (or (car names) "expr") (expr-type key)
                                                   number (expr-typmod key) nil nil nil nil nil
                                                   collation t))
                            rows)))))
       database :index)
      (maphash
       (lambda (name sequence)
         (declare (ignore name))
         (when (or (null relation-oid) (= relation-oid (pg-sequence-oid sequence)))
           (loop for column across +sequence-relation-columns+
                 do (push (sql-attribute-row (pg-sequence-oid sequence) (pg-column-name column)
                                             (pg-column-type column) (pg-column-attnum column) -1 t)
                          rows))))
       (catalog-visible-sequences database))
      (setf rows (sort rows #'attribute-row-before-p))
      (if relation-oid rows
          (merge 'list (mapcar #'copy-seq +system-attribute-rows+) rows #'attribute-row-before-p)))))
