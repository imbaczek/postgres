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

(cl-spec:defproperty partition-assignment-rounds-decimal-bounds
    ((tenths (range integer -500000 500000)))
  (:about cook-range-endpoint)
  (:trials (:normal 128))
  (multiple-value-bind (whole digit) (truncate (abs tenths) 10)
    (let* ((column (make-pg-column :attnum 1 :name "k" :type :int8 :typmod -1))
           (literal (format nil "~:[~;-~]~d.~d" (minusp tenths) whole digit))
           (raw (list :numeric-literal literal))
           (expected (* (signum tenths) (+ whole (if (< digit 5) 0 1)))))
      (= expected (cook-range-endpoint raw column)
         (cook-range-endpoint (list :cast raw :int4 -1) column)))))

(rove:deftest range-bounds-follow-key-assignment-before-null-check
    (unit-check-property 'partition-assignment-rounds-decimal-bounds
                         :seed 280012 :profile :normal :expected-trials 128)
  (let ((key (make-pg-column :attnum 1 :name "k" :type :int8 :typmod -1)))
    (flet ((endpoint (text)
             (let* ((sql (format nil "CREATE TABLE c PARTITION OF p FOR VALUES FROM (~a) TO (MAXVALUE)" text))
                    (bounds (getf (first (parse-statements sql)) :partition-bound)))
               (cook-range-endpoint (first bounds) key))))
      (rove:ok (= -13 (endpoint "-12.5")))
      (rove:ok (= 13 (endpoint "+12.5")))
      (rove:ok (= #xffffffff (endpoint "'4294967295'::oid")))
      (rove:ok (= 42 (endpoint "'42'::text::smallint")))
      (rove:ok (signals-sqlstate-p "22003" (endpoint "32768::smallint::bigint")))
      (rove:ok (signals-sqlstate-p "42804" (endpoint "NULL::text")))
      (rove:ok (signals-sqlstate-p "42P17" (endpoint "NULL::numeric")))
      (rove:ok (signals-sqlstate-p "42804" (endpoint "'missing'::regclass::bigint")))
      (dolist (input '("1+2" "abs(1)" "nextval('gone')::bigint" "(SELECT 5)"))
        (rove:ok (signals-sqlstate-p "0A000" (endpoint input)))))))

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

(cl-spec:defproperty partition-attribute-map-preserves-live-values
    ((width (range integer 1 32)) (rotation (range integer 0 64))
                                  (gap (range integer 0 32)) (value (range integer -500 500)))
  (:about partition-column-map)
  (:trials (:normal 512))
  ;; Rotate the live columns and interleave a dropped attribute. Check
  ;; physical positions independently of the inverse conversion.
  (let* ((dropped (mod gap (1+ width)))
         (columns (make-array width))
         (physical (make-array (1+ width)))
         (row (make-array width))
         (expected (make-array (1+ width) :initial-element +null+)))
    (dotimes (i width)
      (let* ((j (mod (+ i rotation) width))
             (slot (if (< j dropped) j (1+ j)))
             (name (format nil "c~d" i)))
        (setf (svref columns i) (make-pg-column :attnum (1+ i) :name name :type :int8)
              (svref physical slot) (make-pg-column :attnum (1+ slot) :name name :type :int8)
              (svref row i) (+ value i)
              (svref expected slot) (+ value i))))
    (setf (svref physical dropped) (make-pg-column :attnum (1+ dropped) :dropped-p t))
    (let ((slots (partition-column-map (make-pg-class :columns columns)
                                       (make-pg-class :columns physical))))
      (and (equalp expected (partition-child-row slots (length physical) row))
           (equalp row (partition-parent-row slots expected))))))

(cl-spec:defproperty partition-index-build-preserves-key
    ((n (range integer 0 220)) (layout (range integer 0 127))
                               (value (range integer -32000 32000)))
  (:about inline-index-build-reader)
  (:trials (:normal 512))
  ;; Rotate the text field and index independently. Include short and
  ;; four-byte varlena headers, multibyte text and a nonzero heap offset.
  (let* ((slot (mod layout 3))
         (start (mod layout 8))
         (text (make-string n :initial-element (aref "azλ中" (mod layout 4))))
         (types (vector :int2 :int8 :timestamp))
         (row (vector value (* value 10000000000) (- value)))
         (keys (nth (mod (floor layout 3) 6) '((1 2 3) (3 1) (2) (1 2 1) (3 2 1) (1))))
         (columns (make-array 3)))
    (setf (svref types slot) (if (oddp layout) :varchar :text)
          (svref row slot) text)
    (dotimes (i 3)
      (setf (svref columns i) (make-pg-column :attnum (1+ i) :type (svref types i))))
    (let* ((tuple (form-heap-tuple row columns 42 0 0 0 1))
           (page (make-array (+ (length tuple) start) :element-type '(unsigned-byte 8)))
           (reader (make-index-build-key-reader (make-pg-index :columns keys) columns 42))
           (expected (encode-index-key (loop for i in keys collect (svref row (1- i)))
                                       (loop for i in keys collect (svref types (1- i))))))
      (replace page tuple :start1 start)
      (let ((key (funcall reader page start (length tuple))))
        (fill page 0)
        (if (and (member (1+ slot) keys) (> (+ 4 (sql-text-octet-length text)) +toast-index-target+))
            (null key)
            (equalp expected key))))))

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
                         :partitioned-p t :valid-p t :leaf-format :key-v1)
          (gethash "ci" (database-indexes database))
          (make-pg-index :oid 21 :name "ci" :table-oid 11 :columns '(1) :unique-p t
                         :parent-index-oid 20 :relfilenode 21 :valid-p t :leaf-format :key-v1))
    database))

(cl-spec:defproperty partition-history-matches-physical-inventory
    ((heap (range integer 100 4294967200)) (mode (range integer 0 3)))
  (:about physical-history-catalog-relfilenodes catalog-physical-relfilenode-set)
  (:trials (:normal 256))
  (let* ((*catalog* (make-catalog :cluster-identity "range-proof"))
         (database (partition-test-database))
         (child (gethash "c" (database-tables database)))
         (index (gethash "ci" (database-indexes database))))
    (setf (gethash (database-name database) (catalog-databases *catalog*)) database
          (pg-class-relfilenode child) heap
          (pg-index-relfilenode index) (1+ heap))
    (when (logbitp 0 mode)
      (setf (pg-class-toast child)
            (make-pg-toast :oid 40 :relfilenode (+ heap 2) :index-relfilenode (+ heap 3))))
    (when (logbitp 1 mode)
      (setf (gethash "plain" (database-tables database))
            (make-pg-class :oid 50 :name "plain" :relfilenode (+ heap 4) :columns #())))
    (let ((nodes (physical-history-catalog-relfilenodes (catalog-image-bytes) "range-proof"))
          (expected (catalog-physical-relfilenode-set *catalog*))
          (packed (catalog-relfilenode-search-vector *catalog*))
          (prior (make-hash-table :test #'eql)))
      ;; Redo must remember previous files even after the incoming catalog drops them.
      (setf (gethash (1- heap) prior) t)
      (let ((catalog *catalog*) (*catalog* (make-catalog)))
        (and (= (hash-table-count expected) (hash-table-count nodes) (count-if #'plusp packed))
             (eq prior (catalog-physical-relfilenode-set catalog prior))
             (= (1+ (hash-table-count expected)) (hash-table-count prior))
             (gethash (1- heap) prior)
             (loop for node being the hash-keys of nodes
                   always (and (gethash node expected) (gethash node prior) (find node packed))))))))

(rove:deftest range-replay-preserves-prior-physical-nodes
    (unit-check-property 'partition-history-matches-physical-inventory))

(rove:deftest range-history-rejects-ambiguous-fork-ownership
    (let* ((*catalog* (make-catalog :cluster-identity "range-proof"))
           (database (partition-test-database))
           (parent (gethash "p" (database-tables database)))
           (child (gethash "c" (database-tables database)))
           (parent-index (gethash "pi" (database-indexes database)))
           (child-index (gethash "ci" (database-indexes database))))
      (setf (gethash (database-name database) (catalog-databases *catalog*)) database)
      (flet ((inventory ()
               (physical-history-catalog-relfilenodes (catalog-image-bytes) "range-proof")))
        (rove:ok (= 2 (hash-table-count (inventory))))
        (setf (pg-class-relfilenode parent) 10)
        (rove:ok (rove:signals (inventory) 'simple-error))
        (setf (pg-class-relfilenode parent) nil (pg-index-relfilenode parent-index) 20)
        (rove:ok (rove:signals (inventory) 'simple-error))
        (setf (pg-index-relfilenode parent-index) nil (pg-class-relfilenode child) nil)
        (rove:ok (rove:signals (inventory) 'simple-error))
        (setf (pg-class-relfilenode child) 11 (pg-index-relfilenode child-index) nil)
        (rove:ok (rove:signals (inventory) 'simple-error))
        (setf (pg-index-relfilenode child-index) 21 (pg-index-parent-index-oid child-index) 999)
        (rove:ok (signals-sqlstate-p "XX001" (inventory)))
        (setf (pg-index-parent-index-oid child-index) 20
              (gethash "also_c" (database-tables database)) (copy-pg-class child))
        (rove:ok (rove:signals (inventory) 'simple-error)))))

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

(rove:deftest range-maintenance-keeps-only-with-each-target
    (dolist (sql '("ANALYZE ONLY sales, events, ONLY history"
                   "VACUUM (ANALYZE) ONLY sales, events, ONLY history"))
      (let ((stmt (first (parse-statements sql))))
        (rove:ok (equal (cons (getf stmt :table) (getf stmt :other-tables))
                        '("sales" "events" "history")))
        (rove:ok (equal (getf stmt :only-flags) '(t nil t))))))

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
      (rove:ok (eq (find-range-partition descriptor 4)
                   (pg-class-partition-bound (gethash "c" (database-tables copy)))))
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
    ;; Canonicalizing a decoded link must never repair a mismatched child constraint.
    (rove:ok (invalid-p (lambda (p c i)
                          (declare (ignore p i))
                          (setf (pg-class-partition-bound c)
                                (make-partition-bound :parent-oid 10 :attnum 1 :name "c"
                                                      :oid 11 :lower 5 :upper :maxvalue)))))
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

(cl-spec:defproperty partition-maintenance-integer-grid-covers-clock
    ((origin (range integer -50000 50000))
     (stride (range integer 1 257))
     (clock (range integer -50000 50000))
     (horizon (range integer 0 16)))
  (:about partition-maintenance-targets)
  (:trials (:normal 512))
  (let* ((descriptor (build-range-descriptor 42 1 :int8 1 nil))
         (targets (partition-maintenance-targets descriptor origin stride horizon clock)))
    (and (= (length targets) (1+ horizon))
         (loop for target in targets
               for position from 0
               for lower = (aref target 0)
               for upper = (aref target 1)
               always (and (< lower upper)
                           (zerop (mod (- lower origin) stride))
                           (= (- upper lower) stride)
                           (or (plusp position) (<= lower clock (1- upper)))
                           (or (zerop position)
                               (= lower (aref (nth (1- position) targets) 1))))))))

(rove:deftest partition-maintenance-month-grid-anchors-at-origin
    (let* ((descriptor (build-range-descriptor 42 1 :timestamp 1 nil))
           (origin (sql-timestamp-input "2024-01-31 00:00:00" -1 nil))
           (clock (sql-timestamp-input "2024-02-29 12:00:00" -1 nil))
           (month (make-sql-interval 1 0 0))
           (targets (partition-maintenance-targets descriptor origin month 2 clock))
           (before (partition-maintenance-targets descriptor origin month 1
                                                  (sql-timestamp-input "2023-12-30" -1 nil))))
      (rove:ok (equal '("2024-02-29 00:00:00" "2024-03-31 00:00:00"
                        "2024-04-30 00:00:00")
                      (mapcar (lambda (target) (sql-timestamp-output (aref target 0) nil))
                              targets)))
      (rove:ok (equal '("2023-11-30 00:00:00" "2023-12-31 00:00:00")
                      (mapcar (lambda (target) (sql-timestamp-output (aref target 0) nil))
                              before)))
      (rove:ok (equalp targets
                       (partition-maintenance-targets descriptor origin month 2 clock)))))

(rove:deftest partition-maintenance-diff-uses-bounds-before-names
    (let* ((exact (make-partition-bound :parent-oid 42 :attnum 1 :oid 43
                                        :name "renamed" :lower 0 :upper 10))
           (partial (make-partition-bound :parent-oid 42 :attnum 1 :oid 44
                                          :name "partial" :lower 10 :upper 15))
           (descriptor (build-range-descriptor 42 1 :int8 7 (list partial exact)))
           (targets (partition-maintenance-targets descriptor 0 10 2 0))
           (occupants (make-hash-table :test #'equal)))
      (setf (gethash (aref (first targets) 2) occupants) 46
            (gethash (aref (second targets) 2) occupants) 47
            (gethash (aref (third targets) 2) occupants) 45)
      (let ((rows (partition-maintenance-diff descriptor targets occupants)))
        (rove:ok (equal '("present" "overlap" "name_conflict")
                        (mapcar (lambda (row) (aref row 3)) rows)))
        (rove:ok (equal '("renamed" "p42_p10" "p42_p20")
                        (mapcar (lambda (row) (aref row 2)) rows)))
        (rove:ok (equal '(43 44 45)
                        (mapcar (lambda (row) (aref row 4)) rows)))
        (rove:ok (= 7 (partition-descriptor-generation descriptor))))))

(rove:deftest partition-maintenance-rejects-unrepresentable-grids
    (let* ((descriptor (build-range-descriptor 42 1 :timestamp 1 nil))
           (origin (sql-timestamp-input "2024-01-01 00:00:00.5" -1 nil)))
      (rove:ok (signals-sqlstate-p
                "22008"
                (partition-maintenance-targets descriptor origin (make-sql-interval 0 0 1000000)
                                               0 origin 0)))
      (rove:ok (signals-sqlstate-p
                "22023"
                (partition-maintenance-targets descriptor origin (make-sql-interval 1 1 0)
                                               0 origin)))
      (rove:ok (signals-sqlstate-p
                "22023"
                (partition-maintenance-targets
                 descriptor origin
                 (make-sql-interval 1 1 (- +sql-microseconds-per-day+)) 0 origin)))
      (rove:ok (signals-sqlstate-p
                "22023"
                (partition-maintenance-targets descriptor origin (make-sql-interval 0 0 0)
                                               0 origin)))
      (rove:ok (signals-sqlstate-p
                "22023"
                (partition-maintenance-targets descriptor origin (make-sql-interval 1 0 0)
                                               129 origin)))))

(cl-spec:defproperty partition-maintenance-policy-codec-preserves-grid
    ((origin (range integer -50000 50000))
     (stride (range integer 1 257))
     (clock (range integer -50000 50000))
     (horizon (range integer 0 16)))
  (:about partition-maintenance-policy-from-sexp)
  (:trials (:normal 512))
  (let* ((descriptor (build-range-descriptor 42 1 :int8 1 nil))
         (policy (make-partition-maintenance-policy
                  :parent-oid 42 :key-type :int8 :origin origin
                  :stride-kind :fixed :stride stride :horizon horizon
                  :revision 7))
         (restored (partition-maintenance-policy-from-sexp
                    (partition-maintenance-policy-to-sexp policy))))
    (and (equal (partition-maintenance-policy-to-sexp policy)
                (partition-maintenance-policy-to-sexp restored))
         (equalp (partition-maintenance-targets descriptor origin stride horizon clock)
                 (partition-maintenance-targets
                  descriptor (partition-maintenance-policy-origin restored)
                  (partition-maintenance-policy-interval restored)
                  (partition-maintenance-policy-horizon restored) clock)))))

(rove:deftest partition-maintenance-generated-contracts
    (unit-check-property 'partition-maintenance-integer-grid-covers-clock
                         :seed 270 :profile :normal :expected-trials 512)
  (unit-check-property 'partition-maintenance-policy-codec-preserves-grid
                       :seed 271 :profile :normal :expected-trials 512))

(cl-spec:defproperty partition-retention-selects-complete-prefix
    ((origin (range integer -500 500))
     (stride (range integer 1 32))
     (clock (range integer -500 500))
     (keep (range integer 0 8))
     (limit (range integer 1 12)))
  (:about partition-retention-targets)
  (:trials (:normal 512))
  (let* ((bounds (loop for index from -10 to 10
                       unless (zerop (mod index 3))
                         collect (make-partition-bound
                                  :parent-oid 42 :attnum 1 :oid (+ index 100)
                                  :name (write-to-string index)
                                  :lower (+ origin (* index stride))
                                  :upper (+ origin (* (1+ index) stride)))))
         (descriptor (build-range-descriptor 42 1 :int8 1 bounds))
         (policy (make-partition-maintenance-policy
                  :parent-oid 42 :key-type :int8 :origin origin
                  :stride-kind :fixed :stride stride :horizon 0
                  :retention-count keep :retention-action :detach))
         (cutoff (+ origin (* stride (- (floor (- clock origin) stride) keep))))
         (expected (loop for bound in bounds
                         while (<= (partition-bound-upper bound) cutoff)
                         repeat limit collect bound)))
    (equal expected (partition-retention-targets descriptor policy clock limit))))

(rove:deftest partition-retention-cutoff-and-unbounded
    (let* ((bounds (list
                    (make-partition-bound :parent-oid 42 :attnum 1 :oid 1
                                          :name "old" :lower :minvalue :upper 0)
                    (make-partition-bound :parent-oid 42 :attnum 1 :oid 2
                                          :name "misaligned" :lower 0 :upper 9)
                    (make-partition-bound :parent-oid 42 :attnum 1 :oid 3
                                          :name "active" :lower 9 :upper 20)
                    (make-partition-bound :parent-oid 42 :attnum 1 :oid 4
                                          :name "future" :lower 20 :upper :maxvalue)))
           (descriptor (build-range-descriptor 42 1 :int8 1 bounds))
           (policy (make-partition-maintenance-policy
                    :parent-oid 42 :key-type :int8 :origin 0
                    :stride-kind :fixed :stride 10 :horizon 0
                    :retention-count 0 :retention-action :drop)))
      (rove:ok (equal (subseq bounds 0 2)
                      (partition-retention-targets descriptor policy 15 2)))
      (rove:ok (equal (subseq bounds 0 1)
                      (partition-retention-targets descriptor policy 15 1)))
      (rove:ok (equal (subseq bounds 0 3)
                      (partition-retention-targets descriptor policy 25 4)))
      (rove:ok (equal (subseq bounds 0 3)
                      (partition-retention-targets descriptor policy 100 4)))
      (unit-check-property 'partition-retention-selects-complete-prefix
                           :seed 272 :profile :normal :expected-trials 512)))

(rove:deftest partition-retention-policy-pair-validates
    (let* ((database (partition-test-database))
           (parent (gethash "p" (database-tables database))))
      (flet ((policy (count action)
               (make-partition-maintenance-policy
                :parent-oid 10 :key-type :int8 :origin 0
                :stride-kind :fixed :stride 10 :horizon 2
                :retention-count count :retention-action action)))
        (setf (pg-class-partition-maintenance-policy parent) (policy nil :detach))
        (rove:ok (signals-sqlstate-p "XX001" (validate-partition-catalog database)))
        (setf (pg-class-partition-maintenance-policy parent) (policy 1 nil))
        (rove:ok (signals-sqlstate-p "XX001" (validate-partition-catalog database)))
        (setf (pg-class-partition-maintenance-policy parent) (policy 2147483648 :drop))
        (rove:ok (signals-sqlstate-p "XX001" (validate-partition-catalog database)))
        (setf (pg-class-partition-maintenance-policy parent) (policy 0 :drop))
        (rove:ok (eq database (validate-partition-catalog database))))))

(rove:deftest partition-retention-before-domain-is-empty
    (dolist (type '(:int8 :timestamp :timestamptz))
      (let* ((origin (if (eq type :int8) +int8-min+ -211813488000000000))
             (bound (make-partition-bound :parent-oid 42 :attnum 1 :oid 1
                                          :name "first" :lower :minvalue :upper (1+ origin)))
             (descriptor (build-range-descriptor 42 1 type 1 (list bound)))
             (policy (make-partition-maintenance-policy
                      :parent-oid 42 :key-type type :origin origin
                      :stride-kind :fixed :stride 1 :horizon 0
                      :retention-count 1 :retention-action :detach)))
        (rove:ok (null (partition-retention-targets descriptor policy origin 1)))))
  (dolist (type '(:timestamp :timestamptz))
    (let* ((origin -211813488000000000)
           (bound (make-partition-bound :parent-oid 42 :attnum 1 :oid 1
                                        :name "first" :lower :minvalue :upper (1+ origin)))
           (descriptor (build-range-descriptor 42 1 type 1 (list bound)))
           (policy (make-partition-maintenance-policy
                    :parent-oid 42 :key-type type :origin origin
                    :stride-kind :months :stride 1 :horizon 0
                    :retention-count 2147483647 :retention-action :drop)))
      (rove:ok (null (partition-retention-targets descriptor policy origin 1))))))

(rove:deftest partition-policy-format-is-independent-of-revision
    (let* ((policy (make-partition-maintenance-policy
                    :parent-oid 10 :key-type :int8 :origin 0
                    :stride-kind :fixed :stride 3600 :horizon 2 :revision 7))
           (encoded (partition-maintenance-policy-to-sexp policy)))
      (rove:ok (eql 1 (getf encoded :version)))
      (rove:ok (= 7 (partition-maintenance-policy-revision
                     (partition-maintenance-policy-from-sexp encoded))))
      (remf encoded :version)
      (rove:ok (rove:signals (partition-maintenance-policy-from-sexp encoded) 'simple-error))
      (setf (getf encoded :version) 2)
      (rove:ok (rove:signals (partition-maintenance-policy-from-sexp encoded) 'simple-error)))
  (let* ((database (partition-test-database))
         (parent (gethash "p" (database-tables database))))
    (dolist (revision (list 0 (ash 1 63)))
      (let ((policy (make-partition-maintenance-policy
                     :parent-oid 10 :key-type :int8 :origin 0
                     :stride-kind :fixed :stride 3600 :horizon 2 :revision revision)))
        (rove:ok (signals-sqlstate-p "XX001" (validate-partition-maintenance-policy parent policy)))))))

(rove:deftest restored-partition-policy-must-cover-its-origin-and-horizon
    (flet ((restore (type typmod origin stride horizon)
             (let* ((database (make-database :oid 1 :name "range_test"))
                    (column (make-pg-column :attnum 1 :name "k" :type type :typmod typmod))
                    (policy (make-partition-maintenance-policy
                             :parent-oid 10 :key-type type :origin origin
                             :stride-kind :fixed :stride stride :horizon horizon)))
               (setf (gethash "p" (database-tables database))
                     (make-pg-class :oid 10 :name "p" :columns (vector column)
                                    :partitioning (build-range-descriptor 10 1 type 1 nil)
                                    :partition-maintenance-policy policy))
               (database-from-sexp (database-to-sexp database)))))
      ;; The first cell fits, but the end of the last requested cell does not.
      (let ((top (1- (ash 1 63))))
        (rove:ok (database-p (restore :int8 -1 (- top 2) 1 1)))
        (rove:ok (signals-sqlstate-p "XX001" (restore :int8 -1 (- top 2) 1 2))))
      (dolist (type '(:timestamp :timestamptz))
        (rove:ok (database-p (restore type 0 0 1000000 0)))
        (rove:ok (signals-sqlstate-p "XX001" (restore type 0 1 1000000 0)))
        (rove:ok (signals-sqlstate-p "XX001" (restore type 0 0 1000001 0))))))

(rove:deftest partition-maintenance-policy-validates-binding-and-calendar-codec
    (let* ((database (partition-test-database))
           (parent (gethash "p" (database-tables database)))
           (policy (make-partition-maintenance-policy
                    :parent-oid 10 :key-type :int8 :origin 0
                    :stride-kind :fixed :stride 10 :horizon 2 :revision 7)))
      (setf (pg-class-partition-maintenance-policy parent) policy)
      (rove:ok (eq database (validate-partition-catalog database)))
      (setf (pg-class-partition-maintenance-policy parent)
            (make-partition-maintenance-policy
             :parent-oid 99 :key-type :int8 :origin 0
             :stride-kind :fixed :stride 10 :horizon 2))
      (rove:ok (signals-sqlstate-p "XX001" (validate-partition-catalog database)))
      (setf (pg-class-partition-maintenance-policy parent)
            (make-partition-maintenance-policy
             :parent-oid 10 :key-type :int8 :origin 0
             :stride-kind :months :stride 1 :horizon 2))
      (rove:ok (signals-sqlstate-p "XX001" (validate-partition-catalog database)))
      (setf (pg-class-partition-maintenance-policy parent)
            (make-partition-maintenance-policy
             :parent-oid 10 :key-type :int8 :origin 0
             :stride-kind :fixed :stride (ash 1 63) :horizon 2))
      (rove:ok (signals-sqlstate-p "XX001" (validate-partition-catalog database))))
  (let ((origin (sql-timestamp-input "2024-01-31 05:00:00" -1 nil)))
    (dolist (type '(:timestamp :timestamptz))
      (dolist (spec '((:months 1) (:fixed 86400000000)))
        (let* ((descriptor (build-range-descriptor 42 1 type 1 nil))
               (policy (make-partition-maintenance-policy
                        :parent-oid 42 :key-type type :origin origin
                        :stride-kind (first spec) :stride (second spec)
                        :horizon 2 :enabled-p nil :revision 7))
               (restored (partition-maintenance-policy-from-sexp
                          (partition-maintenance-policy-to-sexp policy))))
          (rove:ok (null (partition-maintenance-policy-enabled-p restored)))
          (rove:ok (= 7 (partition-maintenance-policy-revision restored)))
          (rove:ok (equalp (partition-maintenance-targets
                            descriptor origin (partition-maintenance-policy-interval policy)
                            2 origin)
                           (partition-maintenance-targets
                            descriptor origin (partition-maintenance-policy-interval restored)
                            2 origin))))))))

(rove:deftest partition-automation-policy-codec-and-validation
    (let* ((database (partition-test-database))
           (parent (gethash "p" (database-tables database))))
      (dolist (automatic-p '(nil t))
        (let* ((policy (make-partition-maintenance-policy
                        :parent-oid 10 :key-type :int8 :origin 0
                        :stride-kind :fixed :stride 10 :horizon 2
                        :automatic-p automatic-p))
               (restored (partition-maintenance-policy-from-sexp
                          (partition-maintenance-policy-to-sexp policy))))
          (rove:ok (eq automatic-p
                       (partition-maintenance-policy-automatic-p restored)))
          (setf (pg-class-partition-maintenance-policy parent) restored)
          (if automatic-p
              (rove:ok (signals-sqlstate-p "XX001"
                                           (validate-partition-catalog database)))
              (rove:ok (eq database (validate-partition-catalog database))))))
      (dolist (stride '(59 60))
        (setf (pg-class-partition-maintenance-policy parent)
              (make-partition-maintenance-policy
               :parent-oid 10 :key-type :int8 :origin 0
               :stride-kind :fixed :stride stride :horizon 2
               :automatic-p t))
        (if (< stride +partition-automation-min-int8-stride+)
            (rove:ok (signals-sqlstate-p "XX001"
                                         (validate-partition-catalog database)))
            (rove:ok (eq database (validate-partition-catalog database)))))
      (setf (pg-class-partition-maintenance-policy parent)
            (make-partition-maintenance-policy
             :parent-oid 10 :key-type :int8 :origin 0
             :stride-kind :fixed :stride 10 :horizon 2
             :automatic-p :invalid))
      (rove:ok (signals-sqlstate-p "XX001" (validate-partition-catalog database))))
  (let ((parent (make-pg-class
                 :oid 42 :name "temporal"
                 :partitioning (build-range-descriptor 42 1 :timestamp 1 nil))))
    (dolist (stride '(59999999 60000000))
      (let ((policy (make-partition-maintenance-policy
                     :parent-oid 42 :key-type :timestamp :origin 0
                     :stride-kind :fixed :stride stride :horizon 2
                     :automatic-p t)))
        (if (< stride +partition-automation-min-fixed-stride+)
            (rove:ok (signals-sqlstate-p
                      "XX001" (validate-partition-maintenance-policy parent policy)))
            (rove:ok (null (validate-partition-maintenance-policy parent policy))))))))

(rove:deftest partition-automation-bigint-uses-unix-seconds
    (let ((policy (make-partition-maintenance-policy
                   :parent-oid 42 :key-type :int8 :origin 0
                   :stride-kind :fixed :stride 60 :horizon 1
                   :automatic-p t)))
      (rove:ok (= (partition-auto-policy-clock policy 0) 946684800))
      (rove:ok (= (partition-auto-policy-clock policy -946684800000001) -1))))

(rove:deftest partition-automation-retries-other-due-phase
    (let* ((database (partition-test-database))
           (parent (gethash "p" (database-tables database)))
           (child (gethash "c" (database-tables database)))
           (bound (make-partition-bound :parent-oid 10 :attnum 1 :oid 11
                                        :name "c" :lower 0 :upper 10))
           (policy (make-partition-maintenance-policy
                    :parent-oid 10 :key-type :int8 :origin 0
                    :stride-kind :fixed :stride 10 :horizon 0
                    :retention-count 0 :retention-action :detach))
           (key (partition-auto-key database parent))
           (entry (make-partition-auto-entry))
           (*partition-auto-source-id* :test)
           (*partition-auto-entries* (make-hash-table :test #'equal)))
      (setf (pg-class-partitioning parent)
            (build-range-descriptor 10 1 :int8 4 (list bound))
            (pg-class-partition-bound child) bound
            (gethash key *partition-auto-entries*) entry)
      (rove:ok (eq :create
                   (partition-auto-phase database parent policy 15 nil)))
      (partition-auto-record :test key :create 1)
      (rove:ok (= (partition-auto-entry-last-attempt-at entry)
                  (partition-auto-entry-next-at entry)))
      (partition-auto-record :test key :retention 0
                             (make-condition 'simple-error :format-control "retry"))
      (rove:ok (= (+ (partition-auto-entry-last-attempt-at entry) (partition-auto-delay 2))
                  (partition-auto-entry-next-at entry)))
      (rove:ok (= 1 (partition-auto-entry-work entry)))
      (rove:ok (eq :create (partition-auto-entry-last-phase entry)))
      (rove:ok (eq :retention
                   (partition-auto-entry-last-attempted-phase entry)))
      (rove:ok (eq :create
                   (partition-auto-phase
                    database parent policy 15
                    (partition-auto-entry-last-attempted-phase entry))))))

(rove:deftest partition-automation-invalid-cell-recovers-at-origin
    (let* ((policy (make-partition-maintenance-policy
                    :parent-oid 42 :key-type :timestamp :origin 0
                    :stride-kind :fixed :stride 259200000000000000 :horizon 0))
           (descriptor (build-range-descriptor 42 1 :timestamp 1 nil))
           (entry (make-partition-auto-entry))
           (now (get-internal-real-time)))
      (partition-auto-refresh-entry entry policy descriptor :test -1 now)
      (setf (partition-auto-entry-pause-reason entry) "plan"
            (partition-auto-entry-blocked-action entry) '("plan" nil nil)
            (partition-auto-entry-failures entry) 1
            (partition-auto-entry-last-error entry) "bound out of range")
      (partition-auto-refresh-entry entry policy descriptor :test -1 now)
      (rove:ok (equal "plan" (partition-auto-entry-pause-reason entry)))
      (partition-auto-refresh-entry entry policy descriptor :test 0 now)
      (rove:ok (null (partition-auto-entry-pause-reason entry)))
      (rove:ok (zerop (partition-auto-entry-failures entry)))
      (rove:ok (zerop (partition-auto-entry-next-at entry)))))

(rove:deftest durable-partition-analyze-honors-membership-and-options
    (let* ((database (partition-test-database))
           (child (gethash "c" (database-tables database)))
           (bound (pg-class-partition-bound child)))
      (setf (pg-class-partition-autoanalyze-pending-p child) t)
      (rove:ok (forced-autoanalyze-target-p child))
      (setf (pg-class-autovacuum-options child) '(:autovacuum_enabled nil))
      (rove:ok (null (forced-autoanalyze-target-p child)))
      (setf (pg-class-autovacuum-options child) nil
            (pg-class-partition-bound child) nil)
      (rove:ok (null (forced-autoanalyze-target-p child)))
      (setf (pg-class-partition-bound child) bound)
      (rove:ok (forced-autoanalyze-target-p child))))

(rove:deftest partition-analyze-marker-survives-catalog-rebase
    (let* ((live (make-pg-class :relfilenode 123
                                :partition-autoanalyze-pending-p t))
           (staged (copy-pg-class live))
           (promoted (copy-pg-class staged))
           (entry (make-catalog-transaction-entry :base live)))
      (setf (pg-class-partition-autoanalyze-pending-p live) nil)
      (refresh-promoted-row-array-edit entry staged promoted)
      (rove:ok (null (pg-class-partition-autoanalyze-pending-p promoted)))
      (setf (pg-class-partition-autoanalyze-pending-p live) t)
      (catalog-install-live-table-update live promoted)
      (rove:ok (null (pg-class-partition-autoanalyze-pending-p live)))))
