;;;; Publication expressions and the row choices carried by logical WAL.

(in-package #:pg)

(cl-spec:defproperty publication-filter-survives-catalog
    ((threshold (range integer -5000 5000)) (value (range integer -5000 5000)))
  (:about validate-publication-definition)
  (:trials (:normal 160))
  (with-test-catalog (db)
    (let* ((key (make-pg-column :attnum 1 :name "k" :type :int4))
           (table (make-pg-class :name "t" :oid 17000 :columns (vector key)))
           (sql (format nil "CREATE PUBLICATION p FOR TABLE t WHERE (k >= ~d)" threshold))
           (ast (first (parse-statements sql)))
           (publication (make-pg-publication :name "p" :oid 17100 :tables (getf ast :tables))))
      (setf (gethash "t" (database-tables db)) table)
      (validate-publication-definition publication db)
      (let* ((restored (publication-from-sexp (publication-to-sexp publication)))
             (entry (first (pg-publication-tables restored)))
             (filter (getf entry :filter)))
        (and (eql 17000 (getf entry :table-oid))
             (equal '(1) (catalog-check-expression-attnums filter))
             (eql (>= value threshold) (true-p (eval-expr filter (vector value))))
             (eq +null+ (eval-expr filter (vector +null+))))))))

(rove:deftest stored-publication-filter-uses-table-identity
    (unit-check-property 'publication-filter-survives-catalog :seed 3620))
