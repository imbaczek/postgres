;;;; RANGE routing, immutable descriptor versions and catalog integrity.

(in-package #:pg)

(cl-spec:defproperty range-routing-agrees-with-linear-membership
    ((start (range integer -500 500)) (width (range integer 1 32))
                                      (gap (range integer 0 12)) (count (range integer 0 32))
                                      (offset (range integer -4 1420)))
  (:about find-range-partition)
  (:trials (:normal 512))
  (let* ((key (+ start offset))
         (bounds (loop for i below count
                       for lower = (+ start (* i (+ width gap)))
                       collect (make-partition-bound :parent-oid 99 :attnum 2 :oid (+ 100 i)
                                                     :name (write-to-string i)
                                                     :lower lower :upper (+ lower width))))
         (descriptor (build-range-descriptor 99 2 :int8 1 (reverse bounds))))
    (and (eq (find-if (lambda (bound)
                        (and (<= (partition-bound-lower bound) key)
                             (< key (partition-bound-upper bound))))
                      bounds)
             (find-range-partition descriptor key))
         (loop for bound in bounds
               always (eq bound (find-range-partition descriptor (partition-bound-lower bound))))
         (null (find-range-partition descriptor +null+)))))

(rove:deftest range-bounds-separate-infinity-and-unbounded
    (dolist (type '(:int8 :timestamp :timestamptz))
      (let* ((lo (make-partition-bound :parent-oid 1 :attnum 1 :oid 2 :name "lo"
                                       :lower :minvalue :upper +int8-min+))
             (mid (make-partition-bound :parent-oid 1 :attnum 1 :oid 3 :name "mid"
                                        :lower +int8-min+ :upper +int8-max+))
             (hi (make-partition-bound :parent-oid 1 :attnum 1 :oid 4 :name "hi"
                                       :lower +int8-max+ :upper :maxvalue))
             (descriptor (build-range-descriptor 1 1 type 9 (list mid hi lo))))
        (rove:ok (eq mid (find-range-partition descriptor +int8-min+)))
        (rove:ok (eq mid (find-range-partition descriptor (1- +int8-max+))))
        (rove:ok (eq hi (find-range-partition descriptor +int8-max+)))
        (rove:ok (null (find-range-partition descriptor +null+)))
        (rove:ok (equal (list lo mid hi) (coerce (partition-descriptor-ranges descriptor) 'list))))))

(rove:deftest range-descriptor-rejects-overlap-and-invalid-members
    (let ((first (make-partition-bound :parent-oid 1 :attnum 1 :oid 2 :name "a" :lower 0 :upper 10)))
      (dolist (spec '((9 20) (-5 1) (2 7) (-5 15) (10 10) (5 4) (:maxvalue :maxvalue)
                      (10 :sql-null) (nil 20) (10 9223372036854775808)))
        (let ((other (make-partition-bound :parent-oid 1 :attnum 1 :oid 3 :name "b"
                                           :lower (first spec) :upper (second spec))))
          (rove:ok (signals-sqlstate-p "42P17" (build-range-descriptor 1 1 :int8 1 (list other first))))))
      (dolist (other (list (make-partition-bound :parent-oid 1 :attnum 1 :oid 2 :name "b" :lower 11 :upper 12)
                           (make-partition-bound :parent-oid 9 :attnum 1 :oid 3 :name "b" :lower 11 :upper 12)
                           (make-partition-bound :parent-oid 1 :attnum 2 :oid 3 :name "b" :lower 11 :upper 12)))
        (rove:ok (signals-sqlstate-p "42P17" (build-range-descriptor 1 1 :int8 1 (list first other)))))))

(defun partition-test-database ()
  (let* ((database (make-database :oid 1 :name "range_test"))
         (bound (make-partition-bound :parent-oid 10 :attnum 1 :name "c" :oid 11
                                      :lower 4 :upper :maxvalue))
         (descriptor (build-range-descriptor 10 1 :int8 3 (list bound)))
         (columns (vector (make-pg-column :attnum 1 :name "k" :type :int8 :typmod -1))))
    (setf (gethash "p" (database-tables database))
          (make-pg-class :oid 10 :name "p" :columns columns :indexes '(20) :partitioning descriptor)
          (gethash "c" (database-tables database))
          (make-pg-class :oid 11 :name "c" :columns (catalog-mutation-copy-columns columns)
                         :relfilenode 11 :partition-bound bound :indexes '(21))
          (gethash "pi" (database-indexes database))
          (make-pg-index :oid 20 :name "pi" :table-oid 10 :columns '(1) :unique-p t
                         :partitioned-p t :valid-p t)
          (gethash "ci" (database-indexes database))
          (make-pg-index :oid 21 :name "ci" :table-oid 11 :columns '(1) :unique-p t
                         :parent-index-oid 20 :relfilenode 21 :valid-p t))
    database))

(rove:deftest range-catalog-rejects-one-sided-links
    (let* ((image (database-to-sexp (partition-test-database)))
           (copy (database-from-sexp image))
           (parent (gethash "p" (database-tables copy)))
           (descriptor (pg-class-partitioning parent)))
      (rove:ok (= 3 (partition-descriptor-generation descriptor)))
      (rove:ok (= 11 (partition-bound-oid (find-range-partition descriptor 4))))
      (rove:ok (null (find-range-partition descriptor 3)))
      (rove:ok (null (pg-class-relfilenode parent)))
      (rove:ok (= 20 (pg-index-parent-index-oid (gethash "ci" (database-indexes copy))))))
  (flet ((invalid-p (change)
           (let* ((database (partition-test-database))
                  (tables (database-tables database)))
             (funcall change (gethash "p" tables) (gethash "c" tables)
                      (gethash "ci" (database-indexes database)))
             (signals-sqlstate-p "XX001" (database-from-sexp (database-to-sexp database))))))
    (rove:ok (invalid-p (lambda (p c i) (declare (ignore c i)) (setf (pg-class-relfilenode p) 10))))
    (rove:ok (invalid-p (lambda (p c i) (declare (ignore c i)) (setf (pg-class-partitioning p) nil))))
    (rove:ok (invalid-p (lambda (p c i) (declare (ignore p i)) (setf (pg-class-partition-bound c) nil))))
    (rove:ok (invalid-p (lambda (p c i)
                          (declare (ignore p i))
                          (setf (pg-column-type (aref (pg-class-columns c) 0)) :timestamp))))
    (rove:ok (invalid-p (lambda (p c i) (declare (ignore p i)) (setf (pg-class-indexes c) nil))))
    (rove:ok (invalid-p (lambda (p c i) (declare (ignore p c)) (setf (pg-index-parent-index-oid i) 31))))
    (rove:ok (invalid-p (lambda (p c i) (declare (ignore p c)) (setf (pg-index-unique-p i) nil))))))

(rove:deftest range-catalog-rejects-duplicate-and-orphan-index-pair
    (let ((db (partition-test-database)))
      (setf (pg-class-indexes (gethash "p" (database-tables db))) '(20 20)
            (gethash "orphan" (database-indexes db))
            (make-pg-index :oid 22 :name "orphan" :table-oid 10 :partitioned-p t :valid-p t :columns '(1)))
      (rove:ok (signals-sqlstate-p "XX001" (validate-partition-catalog db)))))
