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

(cl-spec:defproperty publication-union-follows-old-and-new-rows
    ((old (range integer -3 3)) (new (range integer -3 3)) (mask (range integer 0 15)))
  (:about standard-map-selected-changes)
  (:trials (:normal 512))
  (with-test-catalog (db)
    (let* ((column (make-pg-column :attnum 1 :name "k" :type :int4 :typmod -1 :notnull t))
           (table (make-pg-class :name "t" :oid 17000 :columns (vector column)))
           (changes nil) (names nil))
      (setf (gethash "t" (database-tables db)) table)
      (loop for predicate in '(" WHERE (k < 0)" " WHERE (k > 0)" " WHERE (NULL)" "")
            for name in '("neg" "pos" "unknown" "all_keys") for bit from 0
            for sql = (format nil "CREATE PUBLICATION ~a FOR TABLE t~a" name predicate)
            for ast = (first (parse-statements sql))
            for publication = (make-pg-publication :name name :oid (+ 17100 bit) :tables (getf ast :tables))
            do (setf (gethash name (database-publications db))
                     (validate-publication-definition publication db))
               (when (logbitp bit mask) (push name names)))
      (let* ((selection (with-write-lock (logical-capture-publications (list table) :update)))
             (change (make-logical-change :kind :update :database-oid (database-oid db)
                                          :relation-name "t" :relation-oid 17000
                                          :columns (logical-relation-columns table) :key-attnums '(1)
                                          :old-values (vector old) :new-values (vector new)
                                          :publication-selection selection)))
        (logical-resolve-publication-filters change table '(1))
        (let ((decoded (logical-decode-change (logical-encode-change change))))
          (clrhash (database-publications db))
          (standard-map-selected-changes
           (make-logical-transaction :changes (list decoded)) names
           (lambda (item) (push item changes)))
          (flet ((matches (value)
                   (or (logbitp 3 mask)
                       (and (minusp value) (logbitp 0 mask))
                       (and (plusp value) (logbitp 1 mask)))))
            (let* ((before (matches old)) (after (matches new))
                                          (expected (cond ((and before after) :update) (before :delete) (after :insert))))
              (and (eq :update (logical-change-kind decoded))
                   (equalp (vector old) (logical-change-old-values decoded))
                   (equalp (vector new) (logical-change-new-values decoded))
                   (if expected
                       (and (= 1 (length changes))
                            (eq expected (logical-change-kind (first changes)))
                            (equalp (and before (vector old)) (logical-change-old-values (first changes)))
                            (equalp (and after (vector new)) (logical-change-new-values (first changes))))
                       (null changes))))))))))

(rove:deftest stored-publication-filter-uses-table-identity
    (unit-check-property 'publication-filter-survives-catalog :seed 3620))

(cl-spec:defproperty publication-insert-uses-default-identity
    ((key (range integer 1 4)) (primary (range integer 0 1)) (value (range integer -500 500)))
  (:about standard-selected-row)
  (:trials (:normal 64))
  (let* ((columns (loop for i from 1 to 4
                        collect (list :attnum i :name (format nil "c~d" i) :type :int4 :typmod -1 :notnull t)))
         (selection '((:relation-oid 10 :publications ((:name "p" :oid 20 :generation 1 :filter-result nil)))))
         (row (make-logical-change :kind :insert :database-oid 1 :relation-oid 10 :relation-name "t"
                                   :columns columns :key-attnums (list key) :private-key-p (zerop primary)
                                   :publication-selection selection
                                   :new-values (make-array 4 :initial-element value)))
         (decoded (logical-decode-change (logical-encode-change row)))
         (standard (standard-selected-row '("p") decoded)))
    (and (equal (logical-change-key-attnums standard) (and (plusp primary) (list key)))
         (equal (logical-change-key-attnums decoded) (list key))
         (equalp (logical-change-new-values standard) (logical-change-new-values row)))))

(rove:deftest publication-filters-union-before-update-conversion
    (unit-check-property 'publication-union-follows-old-and-new-rows :seed 3621))

(rove:deftest publication-insert-hides-private-fallback
    (unit-check-property 'publication-insert-uses-default-identity :seed 3622))
