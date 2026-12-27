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

(cl-spec:defproperty range-pruning-preserves-every-witness
    ((width (range integer 1 11)) (gap (range integer 0 7))
                                  (count (range integer 1 80)) (pivot (range integer -8 1460)))
  (:about range-comparison-mask)
  (:trials (:normal 512))
  (let ((ranges (coerce (loop for i below count
                              for lo = (* i (+ width gap))
                              collect (make-partition-bound :lower lo :upper (+ lo width)))
                        'simple-vector)))
    (loop for op in '("=" "<" "<=" ">" ">=")
          for test in (list #'= #'< #'<= #'> #'>=)
          for bits = (range-comparison-mask ranges op pivot)
          always (loop for bound across ranges
                       for i from 0
                       for lo = (partition-bound-lower bound)
                       for hi = (partition-bound-upper bound)
                       for witness = (loop for k from lo below hi thereis (funcall test k pivot))
                       ;; At the last integer in an interval, > can keep
                       ;; one extra leaf. The row filter resolves that case.
                       always (or (eq (logbitp i bits) witness)
                                  (and (string= op ">") (= pivot (1- hi))))))))

(rove:deftest range-pruning-respects-qualifiers-and-bindings
    (let* ((d (build-range-descriptor
               10 2 :int8 1
               (loop for lo in '(-10 0 12) for i from 11
                     collect (make-partition-bound :parent-oid 10 :attnum 2 :oid i
                                                   :name (write-to-string i) :lower lo :upper (+ lo 10)))))
           (key '(:col 3 :type :int8))
           (param '(:parameter 1 :type :int8))
           (eq-key (list :binop "=" key param :type :bool))
           (nonkey '(:binop "=" (:col 2 :type :int8) (:const 0 :type :int8) :type :bool))
           (left (list :binop ">" '(:const 0 :type :int4) key :type :bool)))
      (flet ((prune (expr &optional *query-parameter-values*)
               (logand 7 (partition-qual-mask d 1 expr))))
        (rove:ok (= 7 (prune eq-key)))
        (rove:ok (= 7 (prune eq-key #())))
        (rove:ok (= 0 (prune eq-key (vector +null+))))
        (rove:ok (= 0 (prune eq-key #(11))))
        (rove:ok (= 2 (prune eq-key #(0))))
        (rove:ok (= 5 (prune (list :or left eq-key) #(12))))
        (rove:ok (= 0 (prune (list :and left eq-key) #(12))))
        (rove:ok (= 7 (prune (list :or left nonkey))))
        (rove:ok (= 1 (prune (list :and left nonkey))))
        (rove:ok (= 0 (prune (list :is-null key nil))))
        (rove:ok (= 7 (prune (list :is-null key t))))
        (rove:ok (= 7 (prune (list :binop "=" key '(:const 3 :type :numeric)))))
        (rove:ok (= 7 (prune (list :binop "=" key '(:func "random" nil :type :float8))))))))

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

(rove:deftest range-scan-preserves-only-and-plan-identity
    (let* ((parent (gethash "p" (database-tables (partition-test-database))))
           (sources (list (list :table parent :only t)))
           (prepared (list :relations sources :source-relations sources)))
      (dotimes (i 2)
        (let* ((scans (expand-partition-scans prepared))
               (node (getf (first scans) :partition-append)))
          (rove:ok (= 1 (length scans)))
          (rove:ok (equal node (list :append nil nil parent t)))
          (rove:ok (null (partition-subplans-removed node)))))
      (rove:ok (equal '((:only 10)) (second (statement-select-body-shape prepared))))
      (setf (getf (first sources) :only) nil)
      (rove:ok (equal '(10) (second (statement-select-body-shape prepared))))
      (rove:ok (= 1 (partition-subplans-removed (list :append nil nil parent nil))))))

(rove:deftest range-admission-retries-before-grant
    (let ((*catalog-durable-generation* 7) (attempts 0) (grants 0))
      (rove:ok (= 8 (with-partition-plan-retry (recheck generation)
                      (when (= 1 (incf attempts)) (incf *catalog-durable-generation*))
                      (recheck)
                      (incf grants)
                      generation)))
      (rove:ok (= 1 grants))
      (rove:ok (= 2 attempts))
      (rove:ok (signals-sqlstate-p "40001"
                                   (with-partition-plan-retry (recheck)
                                     (incf *catalog-durable-generation*)
                                     (recheck))))))

(cl-spec:defproperty range-move-header-controls-committed-recheck
    ((block (range integer 0 4294967294))
     (offnum (range integer 1 291)) (cid (range integer 0 65535)))
  (:about write-heap-delete-header)
  (:trials (:normal 256))
  (let ((*backend* nil)
        (page (make-array +blcksz+ :element-type '(unsigned-byte 8) :initial-element 0)))
    (page-set-u32 page +heap-tuple-xmin-off+ 41)
    (flet ((mark (b n &optional moving-p)
             (write-heap-delete-header page 0 42 cid b n moving-p)
             (let ((tuple (make-htup :ctid-block (page-u32 page +heap-tuple-ctid-block-off+)
                                     :ctid-offnum (page-u16 page +heap-tuple-ctid-offnum-off+)
                                     :xmax (page-u32 page +heap-tuple-xmax-off+))))
               (and (= cid (page-u32 page +heap-tuple-cid-off+))
                    (heap-delete-committed-action tuple block offnum t)))))
      (and (eq (mark block offnum t) :partition-move-conflict)
           ;; A new delete or update can take over after an aborted move.
           (eq (mark block offnum) :concurrent-delete)
           (equal (mark block (1+ offnum)) (list :follow block (1+ offnum) 42))))))

(rove:deftest range-write-admission-requires-stable-keys
    (let* ((parent (gethash "p" (database-tables (partition-test-database))))
           (descriptor (pg-class-partitioning parent))
           (bound (aref (partition-descriptor-ranges descriptor) 0))
           (column (aref (pg-class-columns parent) 0)))
      (flet ((destinations (input &optional *query-parameter-values*)
               (known-insert-partitions (list :attnums '(1) :rows (list (list input))) descriptor))
             (writes (sets only)
               (partition-write-bounds (list :dml-type :update :sets sets :only only) descriptor)))
        (rove:ok (equal (list bound) (destinations '(:assignment (:const 4 :type :int4) :type :int8))))
        (rove:ok (null (destinations '(:const 3 :type :int8))))
        (rove:ok (equal (list bound) (destinations '(:parameter 1 :type :int8) #(4))))
        (rove:ok (eq :all (destinations '(:parameter 1 :type :int8))))
        (rove:ok (eq :all (destinations '(:func "nextval" nil :type :int8))))
        (rove:ok (eq :all (destinations '(:const 4 :type :numeric))))
        (rove:ok (eq :scanned (writes nil nil)))
        (rove:ok (eq :all (writes (list (list column)) nil)))
        (rove:ok (equal '(:scanned 0) (multiple-value-list (writes (list (list column)) t)))))))

(rove:deftest range-presence-identifies-both-sides-of-move
    (let* ((before (make-pg-class :oid 91 :partition-bound (make-partition-bound)))
           (after (make-pg-class :oid 92 :partition-bound (make-partition-bound)))
           (*query-row-presence* (table-row-presence 4 before))
           (*query-row-presence* (returning-row-presence #(1 2 3) #(10) before #(20) after)))
      (flet ((oid (id) (eval-tableoid (list :tableoid id :table-oid 90))))
        (rove:ok (equal '(92 91 92 91) (mapcar #'oid '(1 2 3 4))))
        (rove:ok (eq +null+ (oid 91)))
        (rove:ok (eq +null+ (oid 5))))))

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
