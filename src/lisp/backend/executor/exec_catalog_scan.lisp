;;;; Restrict virtual catalog work without dropping executor checks.

(in-package #:pg)

(defun catalog-scan-key (clauses position type)
  "Use only top-level equality on the actual source slot. Ignore join
operands, casts, outer Vars and predicates inside OR. All supported name
collations here compare for exact equality. No SQL evaluation at plan time."
  (loop for clause in clauses
        do (multiple-value-bind (slot operator value value-type probe)
               (index-comparison-constant clause)
             (when (and (eql position slot) (equal operator "=")
                        (ecase type
                          (:name (member value-type '(:name :varchar :text)))
                          (:oid (member value-type '(:oid :regclass)))))
               (cond ((null probe) (return value))
                     ((eq (first probe) :parameter) (return probe)))))))

(defun catalog-scan-value (key)
  "Resolve a parameter when the portal scans, never from an earlier Bind.
A missing binding or NULL simply leaves evaluation to the executor."
  (let ((value (if (consp key)
                   (when (bound-scan-parameter-p key)
                     (query-parameter-slot (second key) *query-parameter-values*))
                   key)))
    (unless (eq value +null+) value)))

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
            (sql-class-rows
             (let ((name (key "relname")) (oid (key "oid")))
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
