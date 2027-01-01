;;;; Restrict virtual catalog work without dropping executor checks.

(in-package #:pg)

(defun catalog-scan-key (clauses position type)
  "Match equality on a local name or OID. Index range conversions do not
apply to these virtual columns. Allow the two exact session database
builtins, leaving stored functions and all other expressions to the filter."
  (flet ((match (column value)
           (when (and (eq (first column) :col) (eql position (second column))
                      (ecase type
                        (:name (member (expr-type value) '(:name :varchar :text)))
                        (:oid (member (expr-type value) '(:oid :regclass)))))
             (case (first value)
               (:const (second value))
               (:parameter value)
               (:func
                (when (and (null (third value))
                           (member (second value) '("current_database" "current_catalog") :test #'equal)
                           (null (getf (cdddr value) :builtin-argument-types :unbound))
                           (not (getf (cdddr value) :routine-oid))
                           (not (getf (cdddr value) :routine-signature)))
                  :current-database))))))
    (loop for clause in clauses
            thereis (and (eq (first clause) :binop) (equal (second clause) "=")
                         (or (match (third clause) (fourth clause))
                             (match (fourth clause) (third clause)))))))

(defun catalog-scan-value (key)
  "Resolve keys in the portal. NULL and missing bindings mean no restriction."
  (cond ((eq key :current-database) (sql-current-database))
        ((consp key)
         (when (bound-scan-parameter-p key)
           (let ((value (query-parameter-slot (second key) *query-parameter-values*)))
             (unless (eq value +null+) value))))
        ((not (eq key +null+)) key)))

(defun select-catalog-row-source (relation where)
  "Specialize the existing zero-argument provider on the execution copy.
This narrows only the work spent constructing rows. The normal filter
still handles every predicate, including contradictory and NULL keys."
  (let* ((source (getf relation :row-source))
         (columns (getf relation :columns))
         (offset (getf relation :offset))
         (clauses (where-conjuncts where)))
    (flet ((key (name)
             (let* ((slot (position name columns :key #'pg-column-name :test #'string=))
                    (column (aref columns slot)))
               (catalog-scan-key clauses (+ 1 offset slot) (pg-column-type column)))))
      (or (case source
            ((sql-class-rows sql-database-rows)
             (let ((name (key (if (eq source 'sql-class-rows) "relname" "datname")))
                   (oid (key "oid")))
               (when (or name oid)
                 (lambda () (funcall source (catalog-scan-value name) (catalog-scan-value oid))))))
            (sql-attribute-rows
             (let ((oid (key "attrelid")))
               (when oid (lambda () (funcall source (catalog-scan-value oid))))))
            ((information-tables-rows information-views-rows information-columns-rows
                                      information-element-types-rows information-key-column-usage-rows
                                      information-table-constraints-rows)
             (let* ((elements-p (eq source 'information-element-types-rows))
                    (schema (key (if elements-p "object_schema" "table_schema")))
                    (name (key (if elements-p "object_name" "table_name"))))
               (when (or schema name)
                 (lambda () (funcall source (catalog-scan-value schema) (catalog-scan-value name)))))))
          source))))
