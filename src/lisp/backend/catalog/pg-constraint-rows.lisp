;;;; Constraints, index metadata and their SQL definitions.

(in-package #:pg)

(defun sql-table-constraint-rows ()
  "Snapshot the table constraints visible to this catalog transaction."
  (with-write-lock
    (let ((rows nil))
      (flet ((action-code (action)
               (char-code (ecase action (:no-action #\a) (:restrict #\r) (:cascade #\c)
                                 (:set-null #\n) (:set-default #\d))))
             (attnum-array (attnums)
               (make-catalog-array :int2 (coerce attnums 'simple-vector))))
        (catalog-map-visible-relations
         (lambda (name table)
           (declare (ignore name))
           (loop for column across (pg-class-columns table)
                 for identity = (pg-column-not-null-constraint column)
                 when (and identity (pg-column-notnull column) (not (pg-column-dropped-p column)))
                   do (let ((space (char-code #\Space)))
                        (push (vector (getf identity :oid) (getf identity :name) 2200 (char-code #\n)
                                      nil nil t t (pg-class-oid table) 0 0 space space space
                                      (attnum-array (list (pg-column-attnum column))) +null+ nil 0 t 0 nil)
                              rows)))
           (dolist (check (pg-class-checks table))
             (let ((oid (getf check :oid))
                   (columns (catalog-check-expression-attnums (getf check :expression)))
                   (space (char-code #\Space)))
               (when oid
                 (push (vector oid (getf check :name) 2200 (char-code #\c)
                               nil nil t (getf check :validated)
                               (pg-class-oid table) 0 0 space space space
                               (if columns (attnum-array columns) +null+) +null+ nil 0 t 0 nil)
                       rows))))
           (dolist (constraint (pg-class-foreign-keys table))
             (push (vector (pg-foreign-key-oid constraint) (pg-foreign-key-name constraint)
                           2200 (char-code #\f)
                           (pg-foreign-key-deferrable-p constraint)
                           (pg-foreign-key-initially-deferred-p constraint)
                           t (pg-foreign-key-validated-p constraint)
                           (pg-class-oid table) (pg-foreign-key-referenced-index-oid constraint)
                           (pg-foreign-key-referenced-table-oid constraint)
                           (action-code (pg-foreign-key-update-action constraint))
                           (action-code (pg-foreign-key-delete-action constraint))
                           (char-code (ecase (pg-foreign-key-match-type constraint)
                                        (:simple #\s) (:full #\f) (:partial #\p)))
                           (attnum-array (pg-foreign-key-columns constraint))
                           (attnum-array (pg-foreign-key-referenced-columns constraint))
                           nil 0 t 0 t)
                   rows)))
         (current-database) :table)
        (catalog-map-visible-relations
         (lambda (name index)
           (when (pg-index-constraint-p index)
             (let ((space (char-code #\Space)))
               (push (vector (pg-index-constraint-oid index) name 2200
                             (char-code (if (pg-index-primary-p index) #\p #\u))
                             nil nil t t (pg-index-table-oid index) (pg-index-oid index)
                             0 space space space (attnum-array (pg-index-columns index))
                             +null+ nil 0 t 0 t)
                     rows))))
         (current-database) :index))
      (sort rows #'< :key (lambda (row) (aref row 0))))))

(defun sql-foreign-key-definition (constraint table parent)
  (flet ((columns (table attnums)
           (mapcar (lambda (attnum) (catalog-index-key-sql attnum table t)) attnums))
         (action (action)
           (ecase action (:no-action nil) (:restrict "RESTRICT") (:cascade "CASCADE")
                  (:set-null "SET NULL") (:set-default "SET DEFAULT"))))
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
                           (make-sql-oidvector #(0 0)))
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
                         (sql-index-predicate-display index)
                         (length attributes) (if (pg-index-opclass index)
                                                 (make-sql-oidvector (vector (pg-index-opclass index)))
                                                 (sql-index-operator-class-vector (index-types index table)))
                         (make-sql-oidvector
                          (map 'vector
                               (lambda (key)
                                 (if (integerp key)
                                     (sql-column-collation-oid (aref (pg-class-columns table) (1- key)))
                                     (expr-collation key)))
                               keys)))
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
