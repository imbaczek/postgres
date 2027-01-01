;;;; Constraints, index metadata and their SQL definitions.

(in-package #:pg)

(defun map-catalog-constraints (visit &optional selected)
  "Visit each transaction-visible constraint under catalog exclusion.
Supply the owning table OID, identity, pg_constraint kind, key attributes
in declaration order and the original column, check, foreign key or index."
  (flet ((visit-table (name table)
           (declare (ignore name))
           (let ((owner (pg-class-oid table)))
             (loop for column across (pg-class-columns table)
                   for identity = (pg-column-not-null-constraint column)
                   when (and identity (pg-column-notnull column) (not (pg-column-dropped-p column)))
                     do (funcall visit owner (getf identity :oid) (getf identity :name)
                                 #\n (list (pg-column-attnum column)) column))
             (dolist (check (pg-class-checks table))
               (when (getf check :oid)
                 (funcall visit owner (getf check :oid) (getf check :name)
                          #\c (catalog-check-expression-attnums (getf check :expression)) check)))
             (dolist (key (pg-class-foreign-keys table))
               (funcall visit owner (pg-foreign-key-oid key) (pg-foreign-key-name key)
                        #\f (pg-foreign-key-columns key) key))))
         (visit-index (name index)
           (when (pg-index-constraint-p index)
             (funcall visit (pg-index-table-oid index) (pg-index-constraint-oid index) name
                      (if (pg-index-primary-p index) #\p #\u) (pg-index-columns index) index))))
    (if selected
        (progn
          (visit-table (pg-class-name selected) selected)
          (dolist (index (table-indexes selected))
            (visit-index (pg-index-name index) index)))
        (progn
          (catalog-map-visible-relations #'visit-table (current-database) :table)
          (catalog-map-visible-relations #'visit-index (current-database) :index)))))

(defun sql-foreign-key-action-name (action &optional (no-action "NO ACTION"))
  (ecase action
    (:no-action no-action) (:restrict "RESTRICT") (:cascade "CASCADE")
    (:set-null "SET NULL") (:set-default "SET DEFAULT")))

(defun sql-constraint-rows ()
  "Snapshot installed domain checks and transaction-visible table constraints."
  (with-write-lock
    (let ((rows nil) (space (char-code #\Space)))
      (loop with schema = (sql-namespace-oid "information_schema")
            for (oid domain name) in +information-domain-checks+
            do (push (vector oid name schema (char-code #\c) nil nil t t 0 0 0 space space space
                             +null+ +null+ nil 0 t 0 nil domain)
                     rows))
      (flet ((action-code (action)
               (char-code (ecase action (:no-action #\a) (:restrict #\r) (:cascade #\c)
                                 (:set-null #\n) (:set-default #\d))))
             (attnum-array (attnums)
               (if attnums (make-catalog-array :int2 (coerce attnums 'simple-vector)) +null+)))
        (map-catalog-constraints
         (lambda (table oid name kind columns object)
           (let ((key (char= kind #\f)) (indexed (member kind '(#\p #\u))))
             (push (vector oid name 2200 (char-code kind)
                           (and key (pg-foreign-key-deferrable-p object))
                           (and key (pg-foreign-key-initially-deferred-p object))
                           t (case kind
                               (#\c (getf object :validated))
                               (#\f (pg-foreign-key-validated-p object))
                               (otherwise t))
                           table (cond (key (pg-foreign-key-referenced-index-oid object))
                                       (indexed (pg-index-oid object)) (t 0))
                           (if key (pg-foreign-key-referenced-table-oid object) 0)
                           (if key (action-code (pg-foreign-key-update-action object)) space)
                           (if key (action-code (pg-foreign-key-delete-action object)) space)
                           (if key
                               (char-code (ecase (pg-foreign-key-match-type object)
                                            (:simple #\s) (:full #\f) (:partial #\p)))
                               space)
                           (attnum-array columns)
                           (if key (attnum-array (pg-foreign-key-referenced-columns object)) +null+)
                           nil 0 t 0 (or key (not (null indexed))) 0)
                   rows)))))
      (sort rows #'< :key (lambda (row) (svref row 0))))))

(defun sql-foreign-key-definition (constraint table parent)
  (flet ((columns (table attnums)
           (mapcar (lambda (attnum) (catalog-index-key-sql attnum table t)) attnums))
         (action (action)
           (sql-foreign-key-action-name action nil)))
    (with-output-to-string (stream)
      (let ((parent-name (pg-class-name parent)))
        (format stream "FOREIGN KEY (~{~a~^, ~}) REFERENCES ~a~a(~{~a~^, ~})"
                (columns table (pg-foreign-key-columns constraint))
                (if (sql-public-relation-visible-p parent-name (effective-sql-search-path)) "" "public.")
                (catalog-display-identifier parent-name)
                (columns parent (pg-foreign-key-referenced-columns constraint))))
      (ecase (pg-foreign-key-match-type constraint)
        (:simple nil)
        (:full (write-string " MATCH FULL" stream))
        (:partial (write-string " MATCH PARTIAL" stream)))
      (format stream "~@[ ON UPDATE ~a~]~@[ ON DELETE ~a~]"
              (action (pg-foreign-key-update-action constraint))
              (action (pg-foreign-key-delete-action constraint)))
      (when (pg-foreign-key-deferrable-p constraint)
        (write-string " DEFERRABLE" stream))
      (when (pg-foreign-key-initially-deferred-p constraint)
        (write-string " INITIALLY DEFERRED" stream))
      (unless (pg-foreign-key-validated-p constraint)
        (write-string " NOT VALID" stream)))))

(defun sql-get-constraint-definition (oid &optional pretty)
  (let ((domain (assoc oid +information-domain-checks+)))
    (when domain
      (return-from sql-get-constraint-definition
        (format nil "CHECK (~a)" (if pretty (fifth domain) (fourth domain))))))
  (with-write-lock
    (catalog-map-visible-relations
     (lambda (name table)
       (declare (ignore name))
       (let ((column (find oid (pg-class-columns table)
                           :key (lambda (column)
                                  (and (pg-column-notnull column) (not (pg-column-dropped-p column))
                                       (getf (pg-column-not-null-constraint column) :oid))))))
         (when column
           (return-from sql-get-constraint-definition
             (format nil "NOT NULL ~a" (catalog-display-identifier (pg-column-name column))))))
       (let ((check (find oid (pg-class-checks table) :key (lambda (candidate) (getf candidate :oid)))))
         (when check
           (return-from sql-get-constraint-definition
             (format nil "CHECK (~a)~:[ NOT VALID~;~]"
                     (catalog-check-expression-sql check table :display-p t :pretty pretty)
                     (getf check :validated)))))
       (let ((constraint (find oid (pg-class-foreign-keys table) :key #'pg-foreign-key-oid)))
         (when constraint
           (let ((parent (find-table-by-oid (pg-foreign-key-referenced-table-oid constraint))))
             (unless parent
               (ereport "XX000" "missing referenced relation for constraint ~a" oid))
             (return-from sql-get-constraint-definition
               (sql-foreign-key-definition constraint table parent))))))
     (current-database) :table)
    (catalog-map-visible-relations
     (lambda (name index)
       (declare (ignore name))
       (when (and (pg-index-constraint-p index) (= oid (pg-index-constraint-oid index)))
         (let ((table (find-table-by-oid (pg-index-table-oid index))))
           (unless table
             (ereport "XX000" "missing relation for constraint ~a" oid))
           (return-from sql-get-constraint-definition
             (catalog-table-constraint-sql index table :definition-only-p t)))))
     (current-database) :index)
    +null+))

(defun sql-index-rows ()
  (with-write-lock
    (let ((database (current-database))
          (tables (make-hash-table))
          (rows nil))
      (catalog-map-visible-relations
       (lambda (name table)
         (declare (ignore name))
         (setf (gethash (pg-class-oid table) tables) table)
         (let ((toast (pg-class-toast table)))
           (when toast
             (push (vector (pg-toast-index-oid toast) (pg-toast-oid toast)
                           t t t #(1 2) 2 t t nil nil t nil +null+ 2
                           (sql-index-operator-class-vector '(:oid :int4))
                           (make-sql-oidvector #(0 0)) #(0 0) +null+)
                   rows))))
       database :table)
      (catalog-map-visible-relations
       (lambda (name index)
         (declare (ignore name))
         (let* ((keys (index-key-specifications index))
                (attributes (index-attribute-specifications index))
                (table (gethash (pg-index-table-oid index) tables)))
           (push (vector (pg-index-oid index) (pg-index-table-oid index)
                         (pg-index-unique-p index) (pg-index-primary-p index)
                         (pg-index-valid-p index)
                         (map 'vector (lambda (key) (if (integerp key) key 0)) attributes)
                         (length keys) (pg-index-ready-p index) (pg-index-live-p index)
                         nil nil t (pg-index-nulls-not-distinct-p index)
                         (sql-index-predicate-display index table)
                         (length attributes) (if (pg-index-opclass index)
                                                 (make-sql-oidvector (vector (pg-index-opclass index)))
                                                 (sql-index-operator-class-vector (index-types index table)))
                         (make-sql-oidvector
                          (coerce (index-ordering-collations index table) 'vector))
                         ;; No DESC or nondefault NULL placement is admitted.
                         ;; Like buildint2vector in index.c, exclude INCLUDE columns.
                         (make-array (length keys) :initial-element 0)
                         (sql-index-expressions index table))
                 rows)))
       database :index)
      rows)))

(defun sql-get-index-definition (oid &optional (column 0) pretty)
  "Render visible index metadata using the same key and predicate SQL as bootstrap."
  (with-write-lock
    (let* ((index (find-index-by-oid oid))
           (table (and index (find-table-by-oid (pg-index-table-oid index)))))
      (cond
        ((null table) +null+)
        ((zerop column)
         (catalog-standalone-index-definition-sql
          index table :display-p t :pretty pretty
                      :qualify-p (or (not pretty)
                                     (not (sql-public-relation-visible-p (pg-class-name table)
                                                                         (effective-sql-search-path))))))
        ((<= 1 column (length (index-attribute-specifications index)))
         (catalog-index-key-sql (nth (1- column) (index-attribute-specifications index)) table t pretty))
        (t "")))))
