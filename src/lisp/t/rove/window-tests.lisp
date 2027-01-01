;;;; window-tests.lisp -- ranking, frames and query-level window analysis.
(in-package #:pg)

(cl-spec:defspec-function window-rank-step
    (:args (row-position (range integer 1 10000))
           (prior-rank (range integer 1 10000))
           (prior-dense (range integer 1 10000))
           (peer boolean))
  (:returns list)
  (:post (equal result (if peer (list prior-rank prior-dense)
                           (list row-position (1+ prior-dense))))))

(cl-spec:defproperty forward-window-matches-partition-search
    ((bits (range integer 0 1048575)) (size (range integer 0 20))
                                      (width (range integer 1 20)) (distance (range integer 1 7)))
  (:about make-forward-window-iterator)
  (:trials (:normal 300))
  (let* ((cursor 0)
         ;; A packed sort can overwrite both vectors on every pull.
         (item (cons (vector nil) (vector nil)))
         (source (make-sql-iterator
                  (lambda ()
                    (when (< cursor size)
                      (let ((i cursor))
                        (incf cursor)
                        (setf (svref (car item) 0) (floor i width)
                              (svref (cdr item) 0) (if (logbitp i bits) i +null+))
                        (values item t))))
                  (constantly nil)))
         (result (vector nil nil))
         (reader (make-forward-window-iterator source 1 distance
                                               (lambda (row) (svref row 0)) -1 result result)))
    (unwind-protect
         (and (loop for i below size
                    for end = (min size (* width (1+ (floor i width))))
                    for targets = (loop for j from (1+ i) below end when (logbitp j bits) collect j)
                    for expected = (or (nth (1- distance) targets) -1)
                    always (equalp (sql-iterator-next reader) (vector expected expected)))
              (not (nth-value 1 (sql-iterator-next reader))))
      (close-sql-iterator reader))))

(cl-spec:defproperty window-ranking-peer-sequence
    ((bits (range integer 0 1048575)) (size (range integer 1 20)))
  (:about window-rank-step)
  (:trials (:normal 300))
  (let ((rank 1) (dense 1) (groups 1) (start 1))
    (loop for position from 2 to size
          for peer = (logbitp (- position 2) bits)
          do (unless peer (incf groups) (setf start position))
             (destructuring-bind (next-rank next-dense)
                 (window-rank-step position rank dense peer)
               (setf rank next-rank dense next-dense))
          always (and (= rank start) (= dense groups)))))

(cl-spec:defproperty ntile-uses-only-first-argument
    ((size (range integer 2 32)) (buckets (range integer 1 40)))
  (:about make-window-ntile-projector)
  (:trials (:normal 128))
  (let ((function '(:input (:col 1 :type :int4) :slot 1)))
    (flet ((tiles (initial)
             (let ((project (make-window-ntile-projector function size)))
               ;; A second evaluation would reject the invalid count.
               (loop for i below size
                     for row = (vector (if (zerop i) initial 0) nil)
                     do (funcall project row)
                     collect (aref row 1)))))
      (and (equal (tiles +null+) (make-list size :initial-element +null+))
           (equal (tiles buckets)
                  (loop with remaining = size
                        for number from 1 to buckets
                        for width = (ceiling remaining (1+ (- buckets number)))
                        do (decf remaining width)
                        append (make-list width :initial-element number)))))))

(rove:deftest window-ntile-caches-null-and-positive-counts
    (unit-check-property 'ntile-uses-only-first-argument))

(cl-spec:defproperty moving-input-evaluates-only-selected-rows
    ((amount (range integer -1000000 1000000)) (divisor (range integer -4 4)))
  (:about bind-moving-aggregate-input)
  (:trials (:normal 64))
  (let* ((input '(:binop "/" (:col 1 :type :int4) (:col 2 :type :int4) :type :int4))
         (filter '(:binop "<>" (:col 2 :type :int4) (:const 0 :type :int4) :type :bool)))
    (loop for kind in '(:sum :avg :count-expr)
          for reader = (bind-moving-aggregate-input
                        (list :kind kind :input input :aggregate-filter filter))
          always (and reader
                      (eq +null+ (funcall reader (vector amount 0)))
                      (eq +null+ (funcall reader (vector amount +null+)))
                      (eq +null+ (funcall reader (vector +null+ 1)))
                      (or (zerop divisor)
                          (= (truncate amount divisor) (funcall reader (vector amount divisor))))))))

(cl-spec:defproperty moving-extrema-match-frame-replay
    ((seed (range integer 0 65535)) (width (range integer 1 16)))
  (:about make-moving-window-extremum)
  (:trials (:normal 128))
  (let ((rows (loop for i below 32
                    collect (case (mod (+ seed (* i i) i) 11)
                              (0 +int8-min+) (1 +int8-max+)
                              (otherwise (ldb (byte 2 (mod i 15)) seed))))))
    (loop for kind in '(:min :max)
          for compare in (list #'min #'max)
          for update = (make-moving-window-extremum kind width)
          always
          (loop for value in rows for i from 0
                for start = (max 0 (- (1+ i) width))
                when (>= i width)
                  do (funcall update (nth (- i width) rows) -1 (1- width))
                always (= (reduce compare rows :start start :end (1+ i))
                          (funcall update value 1 (min (1+ i) width)))))))

(cl-spec:defproperty window-remainder-bucket-matches-enumeration
    ((low (range integer -200 200))
     (width (range integer 0 100))
     (period (range integer 1 43))
     (size (range integer 1 100)))
  (:about window-remainder-bucket-demand)
  (:trials (:normal 128))
  (flet ((matches (lag-p rate)
           (flet ((demand (k)
                    (min size (1+ (* rate (max 0 (if lag-p (- k) k)))))))
             (let* ((high (+ low width))
                    (sum (loop for x from low to high sum (demand (rem x period))))
                    (mean (window-remainder-bucket-demand low high (- period) lag-p size #'demand)))
               (< (abs (- mean (/ sum (1+ width)))) 1d-9)))))
    (loop for rate in '(1 1.5d0 100)
          always (and (matches nil rate) (matches t rate)))))

(rove:deftest window-remainder-full-integer-domain
    (unit-check-property 'window-remainder-bucket-matches-enumeration)
  ;; Half of all int4 values are negative. Half of those have remainder -1.
  (flet ((lag-demand (k) (1+ (max 0 (- k)))))
    (rove:ok (= 5/4 (window-remainder-bucket-demand +int4-min+ +int4-max+ 2 t 20 #'lag-demand)))
    (rove:ok (= 1 (window-remainder-bucket-demand +int4-min+ +int4-min+ -1 t 20 #'lag-demand)))))

(rove:deftest moving-extrema-respect-the-partition-budget
    (unit-check-property 'moving-extrema-match-frame-replay)
  (let ((*query-work-memory-bytes* 65536)
        (aggregates '((:kind :min) (:kind :max) (:kind :sum))))
    (rove:ng (moving-window-extrema-fit-p aggregates nil))
    (rove:ok (moving-window-extrema-fit-p aggregates 4000))
    (rove:ng (moving-window-extrema-fit-p aggregates 4096))
    (rove:ok (= 4080 (moving-window-extrema-capacity aggregates 5000)))
    (let ((spool (make-compact-query-row-spool 65536)))
      (rove:ok (moving-window-extrema-fit-p aggregates 4000 spool))
      (setf (query-row-spool-memory-bytes spool) 2048)
      (rove:ng (moving-window-extrema-fit-p aggregates 4000 spool))
      (rove:ok (= 3952 (moving-window-extrema-capacity aggregates 5000 spool)))
      (setf (query-row-spool-memory-bytes spool) 65536)
      (rove:ng (moving-window-extrema-capacity aggregates 5000 spool)))))

(rove:deftest moving-extrema-retire-inverse-readers-before-replay
    (let* ((entries (map 'simple-vector (lambda (v) (cons (cons #() (vector v)) nil)) '(3 4 2 2 5 1)))
           (store (make-indexed-replay-view 6 entries))
           (aggregates '((:kind :min :input (:col 1 :type :int4) :type :int4)))
           (readers (map 'simple-vector #'bind-moving-aggregate-input aggregates)))
      (unwind-protect
           (multiple-value-bind (step close) (make-bounded-window-aggregator store aggregates readers 2)
             (unwind-protect
                  (let ((inverse (copy-list (query-replay-store-readers store))))
                    (rove:ok (equalp #(3) (funcall step '(0) 2)))
                    (rove:ok (and (= 2 (length inverse)) (every #'sql-iterator-next-function inverse)))
                    (rove:ok (equalp #(2) (funcall step '(0) 3)))
                    ;; A third row displaced both earlier candidates. Ties still
                    ;; consume separate slots until the matching rows leave.
                    (rove:ok (equalp #(2) (funcall step '(0) 4)))
                    (rove:ok (every #'sql-iterator-next-function inverse))
                    (rove:ok (equalp #(2) (funcall step '(1) 5)))
                    (rove:ok (notany #'sql-iterator-next-function inverse))
                    (rove:ok (equalp #(1) (funcall step '(2) 6))))
               (funcall close)))
        (close-query-replay-store store))))

(rove:deftest moving-average-requires-replayable-integer-input
    (flet ((admitted (input &optional filter)
             (bind-moving-aggregate-value
              (list :kind :avg :input input :type :numeric :aggregate-filter filter))))
      (dolist (type '(:int2 :int4 :int8))
        (rove:ok (admitted (list :col 1 :type type))))
      (dolist (type '(:numeric :float4 :float8 :interval))
        (rove:ok (not (admitted (list :col 1 :type type)))))
      (rove:ok (not (admitted '(:func "nextval" nil :type :int8))))
      (rove:ok (not (admitted '(:col 1 :type :int4) '(:func "random" nil :type :float8))))))

(rove:deftest moving-aggregate-input-preserves-filter-and-null-semantics
    (unit-check-property 'moving-input-evaluates-only-selected-rows)
  (let* ((comparison '(:binop ">" (:col 1 :type :int4) (:const 0 :type :int4) :type :bool))
         (column (bind-moving-aggregate-input
                  (list :kind :avg :input '(:col 2 :type :int4) :aggregate-filter comparison)))
         (star (bind-moving-aggregate-input
                '(:kind :count :aggregate-filter (:col 1 :type :bool))))
         (constant (bind-moving-aggregate-input '(:kind :count-expr :input (:const nil :type :bool)))))
    ;; A rejected row never needs the second column.
    (rove:ok (eq +null+ (funcall column (vector +null+))))
    (rove:ok (eq +null+ (funcall column #(0))))
    (rove:ok (= 9 (funcall column #(1 9))))
    (rove:ok (eq +null+ (funcall column (vector 1 +null+))))
    (rove:ok (eq t (funcall star #(t))))
    (rove:ok (eq +null+ (funcall star #(nil))))
    (rove:ok (eq +null+ (funcall star (vector +null+))))
    (rove:ok (null (funcall constant #())))))

(rove:deftest moving-window-small-integer-sum-checks-each-input
    (flet ((transition (start type direction &rest input)
             (let* ((totals (vector start))
                    (reader (make-sql-iterator
                             (lambda ()
                               (if input
                                   (values (cons nil (vector (pop input))) t)
                                   (values nil nil))))))
               (unwind-protect
                    (progn
                      (adjust-integer-window-frame reader (length input)
                                                   (vector (bind-moving-aggregate-input '(:kind :sum :input (:col 1 :type :int4))))
                                                   (vector type) (vector 1) totals direction)
                      (aref totals 0))
                 (close-sql-iterator reader)))))
      (let ((maximum #x7fffffffffffffff)
            (minimum (- #x8000000000000000)))
        (rove:ok (signals-sqlstate-p "22003" (transition maximum :int8 1 1 -1)))
        (rove:ok (signals-sqlstate-p "22003" (transition minimum :int8 1 -1 1)))
        (rove:ok (= (transition maximum :numeric 1 1) (1+ maximum)))
        (rove:ok (= (transition maximum :int8 -1 -1) minimum))
        (rove:ok (= (transition minimum :int8 -1 1) maximum)))))

(rove:deftest window-sort-key-invariance-keeps-query-boundaries
    (let* ((outer '(:outer-ref 1 (:func "random" nil :type :float8) :type :float8))
           (fixed (list :subplan (make-sql-subplan :kind :scalar :plan '(:result))))
           (correlated (list :subplan (make-sql-subplan :kind :scalar :plan '(:result) :depths '(1)))))
      (rove:ok (window-invariant-sort-key-p outer))
      (rove:ok (window-invariant-sort-key-p fixed))
      (rove:ok (not (window-invariant-sort-key-p correlated)))
      (dolist (operand (list outer fixed '(:col 1 :type :float8)))
        (rove:ok (not (window-invariant-sort-key-p
                       (list :func "abs" (list (list :cast operand :type :float8)))))))
      (rove:ok (window-invariant-sort-key-p
                '(:func "abs" ((:func "abs" ((:const -1 :type :int4)) :type :int4))
                  :type :int4)))))

(rove:deftest quantified-window-expression-keys-compare-by-value
    (flet ((comparison (kind)
             (list :subplan
                   (make-sql-subplan
                    :kind :any
                    :test (list :window-ref 0 :type :int8
                                :window-key (make-sql-expression-key :value (list :kind kind)))))))
      (rove:ok (selected-expression-equal-p (comparison :rank) (comparison :rank)))
      (rove:ok (not (selected-expression-equal-p (comparison :rank) (comparison :row-number))))))

(rove:deftest window-key-refresh-respects-comparison-and-query-scope
    (let* ((*select-named-windows* nil)
           (window (list :kind :row-number :type :int8))
           (*select-window-functions* (vector window))
           (reference (list :window-ref 0 :type :int8 :window-key nil))
           (opaque (list :window-ref 99 :type :int8 :window-key nil))
           (child (list :targets (list (list :expr opaque))))
           (descriptor (make-sql-subplan :test reference :prepared child))
           (expression (list :func "f" (list (list :subplan descriptor) (list :const opaque))
                             :saved opaque)))
      (resolve-query-window-specifications nil (list (list :expr expression)))
      (rove:ok (equal (sql-expression-key-value (getf (cddr reference) :window-key))
                      (subquery-semantic-key window)))
      (rove:ok (eq (sql-subplan-test descriptor) reference))
      (rove:ok (eq (getf (first (getf child :targets)) :expr) opaque))
      (rove:ok (null (getf (cddr opaque) :window-key)))))

(rove:deftest window-references-lower-only-in-local-operands
    (let* ((reference '(:window-ref 2 :type :int8))
           (literal (list :const reference :type :text))
           (outer (list :outer-ref 1 reference :type :int8))
           (prepared (list :targets (list (list :expr reference))))
           (descriptor (make-sql-subplan :test reference :prepared prepared))
           (subplan (list :subplan descriptor :type :int8))
           (call (list :func "f" (list reference literal outer subplan) :type :int8 :saved reference))
           (result (lower-window-references call 4)))
      (destructuring-bind (column unchanged-literal unchanged-outer unchanged-subplan) (third result)
        (rove:ok (equal column '(:col 7 :type :int8 :window-output t)))
        (rove:ok (eq reference (second unchanged-literal)))
        (rove:ok (eq outer unchanged-outer))
        (rove:ok (eq subplan unchanged-subplan))
        (rove:ok (equal (sql-subplan-test descriptor) column))
        (rove:ok (eq reference (getf (first (getf prepared :targets)) :expr)))
        (rove:ok (eq reference (getf (cdddr result) :saved)))))
  (let ((record '(:single-record "f" nil :type :record)))
    (rove:ok (not (analyzed-expression-contains-set-p record)))
    (rove:ok (analyzed-expression-contains-set-p record :include-single-record t))
    (rove:ok (not (analyzed-expression-contains-set-p
                   (list :const record :type :text) :include-single-record t)))))

(rove:deftest window-free-queries-retain-only-required-key-slots
    (let* ((key '(:const 3 :type :int4 :typmod -1))
           (order (list (list key)))
           (*select-window-functions* #())
           (*select-window-specifications* (vector (list :order order)))
           (*window-key-targets* (list (list :expr key))))
      (let ((*cte-definition-analysis-p* nil))
        (multiple-value-bind (result width keys unused)
            (finalize-query-windows nil order nil nil nil 2)
          (rove:ok (eq result order))
          (rove:ok (and (= width 2) (null keys) (null unused)))))
      (let ((*cte-definition-analysis-p* t))
        (multiple-value-bind (result width keys unused)
            (finalize-query-windows nil nil nil nil nil 2)
          (rove:ok (null result))
          (rove:ok (and (= width 3) (equal keys (list key)) (equal unused '(0))))))))

(rove:deftest window-key-slots-replace-operands-without-changing-payloads
    (let* ((key (aggregate-output-ref 2 :int4))
           (literal (list :const key :type :text))
           (call (list :func "f" (list key literal) :type :int4 :saved key))
           (target (list :expr call))
           (*cte-definition-analysis-p* nil)
           (*select-window-functions* (vector (list :partition (list key)))))
      (multiple-value-bind (order width keys unused)
          (finalize-query-windows (list target) nil nil nil nil 2)
        (rove:ok (null order))
        (rove:ok (= width 3))
        (rove:ok (equal keys (list key)))
        (rove:ok (null unused)))
      (rove:ok (equal (getf (aref *select-window-functions* 0) :partition)
                      `((:col 3 :type :int4 :typmod -1 :window-input-expression ,key))))
      (let ((planned (getf target :expr)))
        (rove:ok (equal (first (third planned))
                        `(:col 3 :type :int4 :typmod -1 :window-input-expression ,key)))
        (rove:ok (eq key (second (second (third planned)))))
        (rove:ok (eq key (getf (cdddr planned) :saved))))))

(cl-spec:defproperty window-buffering-cost-bounds
    ((rows (range integer 1 100000)) (base (range integer 0 1000)))
  (:about explain-window-cost)
  (:trials (:normal 150))
  (let ((prefix '(:functions ((:kind :sum)) :frame (:rows :current)))
        (whole '(:functions ((:kind :sum)) :frame (:rows :unbounded-following))))
    (multiple-value-bind (stream-count stream-start stream-cost)
        (explain-window-cost prefix rows base (+ base rows) nil)
      (multiple-value-bind (buffer-count buffer-start buffer-cost)
          (explain-window-cost whole rows base (+ base rows) nil)
        (and (= rows stream-count buffer-count)
             (= stream-cost buffer-cost)
             (= stream-start base)
             (<= base buffer-start buffer-cost)
             (if (= rows 1) (= stream-start buffer-start) (< stream-start buffer-start)))))))

(cl-spec:defproperty window-operator-cost-scales-with-input
    ((rows (range integer 1 5000)) (depth (range integer 1 10)))
  (:about window-function-cost-units explain-window-cost)
  (:trials (:normal 64))
  (let* ((column '(:col 1 :type :int4))
         (argument (loop with expr = column repeat depth
                         do (setf expr (list :binop "+" expr column :type :int4))
                         finally (return expr)))
         (filter (list :not (list :binop "<" column '(:const 0 :type :int4) :type :bool)))
         (sum (list :kind :sum :input argument :aggregate-filter filter))
         (stage (list :functions (list sum) :frame '(:rows :current))))
    (multiple-value-bind (estimated startup total) (explain-window-cost stage rows 0 15 nil)
      (and (= estimated rows) (zerop startup)
           (< (abs (- total (+ 15 (* rows 0.0025d0 (+ depth 6))))) 1d-9)))))

(cl-spec:defproperty window-typmod-cost-follows-relabel
    ((old (range integer 1 50)) (new (range integer 1 50)) (scale (range integer -8 8)))
  (:about scalar-cast-cost-units)
  (:trials (:normal 64))
  (flet ((cost (type source target)
           (scalar-cast-cost-units
            (list :cast (list :col 1 :type type :typmod source) :type type :typmod target))))
    (let ((expected (if (<= old new) 0 1))
          (source (sql-numeric-typmod old scale)))
      (and (= expected (cost :varchar (+ 4 old) (+ 4 new)))
           (= expected (cost :numeric source (sql-numeric-typmod new scale)))
           (= 1 (cost :numeric source (sql-numeric-typmod new (1+ scale))))))))

(cl-spec:defproperty window-shifted-offset-demand
    ((base (range integer -500 500)) (shift (range integer -500 500))
                                     (rows (range integer 1 200)))
  (:about window-relative-mean-demand window-lookup-startup-rows)
  (:trials (:normal 128))
  (let* ((column (make-pg-column-statistics
                  :null-fraction 0.25d0
                  :most-common-values (list (cons base 0.5d0) (cons (1+ base) 0.25d0))))
         (table (make-pg-class :statistics (make-pg-table-statistics :columns (vector column))))
         (expr (list :binop "-" (list :const shift :type :int4) '(:col 1 :type :int4) :type :int4))
         (offset (list :col 3 :type :int4 :window-input-expression expr)))
    (loop for kind in '(:lead :lag)
          for sign in '(1 -1)
          for function = (list :kind kind :input (list '(:col 1 :type :int4) offset))
          for actual = (window-lookup-startup-rows function table rows '(:range :current) nil nil)
          always (= actual
                    (/ (loop for sample in (list base base (1+ base) nil)
                             sum (if sample (min rows (max 1 (1+ (* sign (- shift sample))))) 1))
                       4)))))

(cl-spec:defproperty window-paired-offset-demand
    ((x (range integer -500 500)) (y (range integer -500 500)) (rows (range integer 1 200)))
  (:about window-relative-mean-demand)
  (:trials (:normal 128))
  (flet ((column (value)
           (make-pg-column-statistics :null-fraction 0.25d0
                                      :most-common-values (list (cons value 0.5d0) (cons (1+ value) 0.25d0))))
         (demand (n) (min rows (max 1 (1+ n)))))
    (let* ((stats (make-pg-table-statistics :columns (vector (column x) (column y))))
           (table (make-pg-class :statistics stats))
           (expr '(:binop "-" (:col 1 :type :int4) (:col 2 :type :int4) :type :int4)))
      (= (window-relative-mean-demand table expr #'demand nil rows)
         (/ (loop for a in (list x x (1+ x) nil)
                  sum (loop for b in (list y y (1+ y) nil)
                            sum (if (and a b) (demand (- a b)) 1)))
            16)))))

(rove:deftest window-computed-offset-statistics
    (unit-check-property 'window-shifted-offset-demand)
  (unit-check-property 'window-paired-offset-demand)
  (let* ((column (make-pg-column-statistics :null-fraction 0.0d0 :histogram-bounds '(1 5 9)))
         (table (make-pg-class :statistics (make-pg-table-statistics :columns (vector column))))
         (key '(:col 1 :type :int4)))
    (flet ((estimate (op value)
             (window-relative-mean-demand
              table (list :binop op key (list :const value :type :int4) :type :int4) #'1+ nil 20)))
      (rove:ok (= 9 (estimate "+" 3)))
      (rove:ng (estimate "+" +int4-max+))
      (rove:ng (estimate "/" 0))
      (rove:ng (estimate "%" 0))
      ;; Each bucket spans residues 1, 2, 3, 0, 1, plus the current row.
      (rove:ok (< (abs (- (estimate "%" 4) 2.4d0)) 1d-9)))))

(cl-spec:defproperty window-computed-key-cost
    ((rows (range integer 1 5000)) (distinct (range integer 1 100)))
  (:about explain-window-group-size window-key-cost)
  (:trials (:normal 64))
  (let* ((stats (make-pg-column-statistics :distinct-count distinct :null-fraction 0d0))
         (table (make-pg-class :statistics (make-pg-table-statistics :columns (vector stats))))
         (input '(:binop "+" (:col 1 :type :int4) (:col 1 :type :int4) :type :int4))
         (key (list :col 2 :type :int4 :window-input-expression input)))
    (and (= (/ rows (min rows distinct)) (explain-window-group-size table (list key) rows))
         (= (* rows 0.0025d0) (window-key-cost (list key) rows)))))

(rove:deftest window-operator-cost-coverage
    (unit-check-property 'window-operator-cost-scales-with-input)
  (unit-check-property 'window-computed-key-cost)
  (rove:ng (window-key-cost '((:subplan nil)) 1000))
  (unit-check-property 'window-typmod-cost-follows-relabel)
  (rove:ng (scalar-cast-cost-units '(:cast (:col 1) :typmod -1)))
  (rove:ok (= 2 (scalar-cast-cost-units '(:cast (:col 1 :type :json) :type :jsonb :typmod -1))))
  (rove:ok (= 3 (scalar-cast-cost-units '(:cast (:col 1 :type :int4) :type :varchar :typmod 8))))
  (let ((function '(:kind :sum
                    :input (:binop "+" (:col 1) (:parameter 1 :type :int4))
                    :aggregate-filter (:binop "<" (:parameter 2 :type :int4) (:col 2)))))
    (rove:ok (= 3 (window-function-cost-units function nil))))
  (dolist (field '(:input :aggregate-filter))
    (dolist (operand '((:func "unknown" nil)
                       (:func "abs" ((:subplan nil)) :builtin-argument-types (:int4))
                       (:cast (:col 1 :type :int4-array) :type :int8-array :typmod -1)
                       (:cast (:col 1 :type :timestamp :typmod -1) :type :timestamp :typmod 3)))
      (let ((function (list :kind :sum field (list :binop "+" '(:col 1) operand))))
        (rove:ok (null (window-function-cost-units function nil)))))))

(rove:deftest window-cost-accumulates-finite-routine-charges
    (let* ((routine (make-pg-routine :oid 10001 :cost 2.0f38))
           (call (list :func "costly" '((:col 1 :type :int4))
                       :routine-oid 10001 :portal-inline-routine routine))
           (sum (list :kind :sum :input (list :binop "+" call call)))
           (stage (list :functions (list sum sum) :frame '(:rows :current))))
      (multiple-value-bind (rows startup total) (explain-window-cost stage 100 0 15 nil)
        (rove:ok (= rows 100))
        (rove:ok (zerop startup))
        (rove:ok (< 1.99d38 total 2.01d38)))
      (setf (pg-routine-cost routine) sb-ext:single-float-positive-infinity)
      (rove:ok (null (window-function-cost-units sum nil)))))

(cl-spec:defproperty window-range-estimate-matches-lazy-reader
    ((peers (range integer 1 5)) (distance (range integer 1 24))
                                 (offset (range integer 0 6)))
  (:about window-range-lookup-startup-rows)
  (:trials (:normal 32))
  (let* ((*backend* nil)
         (*query-work-memory-bytes* 65536)
         (rows (* 16 peers))
         (column (make-pg-column-statistics :distinct-count 16 :null-fraction 0.0d0))
         (table (make-pg-class :statistics (make-pg-table-statistics :columns (vector column))))
         (key '(:col 1 :type :int4))
         (nth (list :const distance :type :int4))
         (bound (list :following (list :const offset :type :int4))))
    (loop for (kind tail head ignore-p) in
                                        (list (list :nth-value bound bound nil)
                                              (list :nth-value bound :current t)
                                              (list :lead :current '(:preceding (:const 1 :type :int4)) nil)
                                              (list :first-value :unbounded-following bound nil)
                                              (list :last-value bound :current nil)
                                              (list :lag '(:preceding (:const 2 :type :int4)) '(:preceding (:const 4 :type :int4)) nil))
          always
          (let* ((seen 0)
                 (input (make-sql-iterator
                         (lambda ()
                           (when (< seen rows)
                             (let ((value (floor seen peers)))
                               (incf seen)
                               (values (vector (if (oddp distance) (- value) value)) t))))))
                 (function (list :kind kind :slot 1 :type :int4
                                 :input (if (member kind '(:lead :lag :nth-value)) (list key nth) (list key))
                                 :null-treatment (when ignore-p :ignore)))
                 (stage (list :functions (list function) :order (list (cons key (oddp distance)))
                              :frame (list :range-offset tail head)
                              :width 2 :sort-required nil))
                 (reader (make-window-plan-iterator input stage)))
            (unwind-protect
                 (and (sql-iterator-next reader)
                      (= seen (explain-window-startup-rows stage rows table)))
              (close-sql-iterator reader))))))

(cl-spec:defproperty explain-decimal-matches-fixed-format
    ((n (range integer 0 999999999)) (scale (range integer 0 9)))
  (:about write-explain-decimal)
  (:trials (:normal 256))
  (loop for x in (list (/ n (expt 10.0d0 scale)) (/ (+ n 0.5d0) 100.0d0)
                       (/ (+ n 0.5d0) 1000.0d0))
        always (and (string= (format nil "~,2f" x)
                             (with-output-to-string (s) (write-explain-decimal s x)))
                    (string= (format nil "~,3f" x)
                             (with-output-to-string (s) (write-explain-decimal s x 3))))))

(rove:deftest explain-decimal-boundaries
    (unit-check-property 'explain-decimal-matches-fixed-format)
  (dolist (x '(0.0d0 -0.0d0 0.00499d0 0.005d0 0.00501d0 9.999d0
               0.000499d0 0.0005d0 0.000501d0 999999999.9995d0 1.0d9
               9999999999.995d0 1.0d10 1.0d30 -12.25d0 1.25 1/4 300))
    (rove:ok (string= (format nil "~,2f" x)
                      (with-output-to-string (s) (write-explain-decimal s x))))
    (rove:ok (string= (format nil "~,3f" x)
                      (with-output-to-string (s) (write-explain-decimal s x 3))))))

(cl-spec:defproperty window-unknown-range-peer-demand
    ((groups (range integer 2 80)) (peers (range integer 1 12)))
  (:about window-range-lookup-startup-rows)
  (:trials (:normal 32))
  (let* ((rows (* groups peers))
         (column (make-pg-column-statistics :distinct-count groups :null-fraction 0.0d0))
         (table (make-pg-class :statistics (make-pg-table-statistics :columns (vector column))))
         (expected (min rows (+ 1 peers (/ rows 3)))))
    (loop for (type offset) in '((:int4 (:parameter 1 :type :int4))
                                 (:int8 (:binop "/" (:const 1) (:const 0) :type :int8))
                                 (:float8 (:const 2.5d0 :type :float8))
                                 (:timestamp (:parameter 1 :type :interval)))
          for key = (list :col 1 :type type)
          for stage = (list :functions (list (list :kind :last-value :input (list key)))
                            :order (list (list key))
                            :frame (list :range-offset (list :following offset) :current))
          always (and (< (abs (- expected (explain-window-startup-rows stage rows table))) 1d-8)
                      (progn
                        (setf (getf stage :functions) (list (list :kind :first-value :input (list key)))
                              (getf stage :frame) (list :range-offset :unbounded-following (list :following offset)))
                        (< (abs (- (+ 1 (/ rows 3)) (explain-window-startup-rows stage rows table))) 1d-8))))))

(rove:deftest window-range-lookup-costs
    (unit-check-property 'window-range-estimate-matches-lazy-reader)
  (unit-check-property 'window-unknown-range-peer-demand)
  (let* ((key '(:col 1 :type :int4))
         (stage (list :functions (list (list :kind :lead :input (list key)))
                      :partition (list key) :order (list (list key))
                      :frame '(:range-offset (:following (:const 100 :type :int4)) :current)))
         (table (make-pg-class)))
    (rove:ok (= 5 (explain-window-startup-rows stage 1000 table)))
    (setf (getf stage :frame) '(:range-offset (:following (:parameter 1 :type :int4)) :current))
    (rove:ok (= 5 (explain-window-startup-rows stage 1000 table)))
    (setf (getf stage :frame) '(:range-offset (:following (:const -1 :type :int4)) :current))
    (rove:ok (null (explain-window-startup-rows stage 1000 table)))))

(rove:deftest window-cost-follows-first-frame
    (unit-check-property 'window-buffering-cost-bounds)
  (let* ((column (make-pg-column-statistics :distinct-count 9 :null-fraction 0.1d0))
         (stats (make-pg-table-statistics :columns (vector column)))
         (table (make-pg-class :statistics stats))
         (key '(:col 3 :type :int4 :window-input-expression (:col 1 :type :int4)))
         (partition (list key))
         (order (list (list key)))
         (count '((:kind :count))))
    (flet ((demand (functions frame partition order)
             (explain-window-startup-rows
              (list :functions functions :frame frame :partition partition :order order)
              1000 table)))
      (rove:ok (= 1000 (demand count '(:range :current) nil nil)))
      (rove:ok (= 101 (demand count '(:range :current) nil order)))
      (rove:ok (= 100 (demand count '(:range :current) partition order)))
      (rove:ok (= 100 (demand '((:kind :cume-dist)) '(:rows :current) partition order)))
      (rove:ok (= 1 (demand count '(:rows :current) partition order))))
    (let* ((frame '(:range-offset :current (:preceding (:const 5 :type :int4))))
           (stage (list :functions count :frame frame :order order)))
      (rove:ok (= 1000 (explain-window-startup-rows stage 1000 table)))
      (rove:ok (third (multiple-value-list (explain-window-cost stage 1000 0 15 table))))
      (setf (getf stage :functions) '((:kind :min :input (:col 1 :type :int4))))
      (rove:ok (= 30 (nth-value 2 (explain-window-cost stage 1000 0 15 table))))
      (setf (getf stage :functions) '((:kind :min :input (:col 1 :type :text))))
      (rove:ok (equal '(1000) (multiple-value-list (explain-window-cost stage 1000 0 15 table)))))
    (rove:ok (equal '(1000)
                    (multiple-value-list
                     (explain-window-cost '(:functions ((:kind :lead :input ((:col 1) (:col 1))))
                                            :frame (:range :current))
                                          1000 0 15 table))))))

(rove:deftest forward-window-position-ring
    (unit-check-property 'forward-window-matches-partition-search))

(rove:deftest window-ranking-contracts
    (let ((data (cl-spec:result-data
                 (cl-spec:check-function 'window-rank-step :trials 300 :seed 42))))
      (rove:ok (eq (getf data :status) :passed) (format nil "~s" data)))
  (unit-check-property 'window-ranking-peer-sequence))

(cl-spec:defproperty scalar-window-partition-reset
    ((size (range integer 4 25)) (rows-p boolean))
  (:about make-window-group-iterator reset-window-aggregates)
  (:trials (:normal 32))
  (let ((sql (format nil "SELECT i, count(*) OVER w, count(x) OVER w, min(x) OVER w, max(x) OVER w,
                         (sum(x::bigint) OVER w)::bigint, (avg(x) OVER w)::int
                    FROM (SELECT i, CASE WHEN (i-1)/2%2=0 THEN i ELSE NULL END AS x
                            FROM generate_series(1,~d) s(i)) q
                  WINDOW w AS (~a)
                   ORDER BY i"
                     size (if rows-p
                              "PARTITION BY (i-1)/2 ORDER BY i ROWS UNBOUNDED PRECEDING"
                              "ORDER BY (i-1)/2 RANGE BETWEEN CURRENT ROW AND CURRENT ROW"))))
    (equal (subquery-test-rows sql)
           (loop for i from 1 to size
                 for group = (floor (1- i) 2)
                 for first = (1+ (* 2 group))
                 for last = (if rows-p i (min size (1+ first)))
                 for count = (1+ (- last first))
                 collect (if (evenp group)
                             (list i count count first last (if (= count 1) first (+ first last)) last)
                             (list i count 0 +null+ +null+ +null+ +null+))))))

(rove:deftest scalar-window-partition-reset-check
    (unit-check-property 'scalar-window-partition-reset)
  (let* ((*datum-origin-capture* nil)
         (*statement-statistics-store* nil)
         (transition (make-window-transition))
         (descriptors '((:kind :min :type :text)))
         (value (make-string 8192 :initial-element #\x)))
    (bind-scalar-window-group transition descriptors)
    (let ((states (window-transition-states transition)))
      (step-scalar-aggregate-states states (window-transition-scalar-kinds transition) (vector value))
      (let ((snapshot (window-group-results transition descriptors)))
        (rove:ok (eq value (aref snapshot 0)))
        (reset-window-aggregates transition descriptors)
        (rove:ok (eq states (window-transition-states transition)))
        (rove:ok (eq +null+ (aref states 0)))
        (rove:ok (null (aref snapshot 0)))))))

(rove:deftest window-ranking-and-frames
    (dolist (case
                '(("SELECT row_number() OVER (),rank() OVER (),dense_rank() OVER ()" ((1 1 1)))
                  ("SELECT d.x,rank() OVER w,dense_rank() OVER w,sum(d.x) OVER w FROM (SELECT 2 AS x UNION ALL SELECT 1 UNION ALL SELECT 2) d WINDOW w AS (ORDER BY d.x) ORDER BY d.x"
                   ((1 1 1 1) (2 2 2 5) (2 2 2 5)))
                  ("SELECT d.x,sum(d.x) OVER (ORDER BY d.x ROWS UNBOUNDED PRECEDING) FROM (SELECT 1 AS x UNION ALL SELECT 2 UNION ALL SELECT 3) d ORDER BY d.x" ((1 1) (2 3) (3 6)))
                  ("SELECT d.x,sum(d.x) OVER (ORDER BY d.x ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) FROM (SELECT 1 AS x UNION ALL SELECT 2) d ORDER BY d.x" ((1 3) (2 3)))
                  ("SELECT sum(sum(d.x)) OVER () FROM (SELECT 1 AS x UNION ALL SELECT 2) d GROUP BY d.x" ((3) (3)))
                  ("SELECT row_number() OVER () WHERE false" ())
                  ("SELECT DISTINCT rank() OVER () FROM (SELECT 1 UNION ALL SELECT 2) d" ((1)))
                  ("SELECT (SELECT row_number() OVER ()+d.x) FROM (SELECT 4 AS x) d" ((5)))
                  ("SELECT count(*) OVER (),row_number() OVER () FROM (SELECT count(*) FROM (SELECT 1 WHERE false) q) d" ((1 1)))))
      (rove:ok (equal (second case) (subquery-test-rows (first case))) (first case))))

(rove:deftest relative-window-readers-stay-within-each-partition
    ;; Cross the packing threshold but keep the integer run resident.
    (let ((*query-work-memory-bytes* 65536))
      (rove:ok
       (equal (loop for x from 1 to 1000
                    for target = (+ x (mod x 3))
                    collect (list x
                                  (if (and (<= target 1000) (= (floor x 3) (floor target 3))) target (- x))
                                  (if (or (= x 1) (zerop (mod x 3))) (- x) (1- x))))
              (subquery-test-rows
               "SELECT x,lead(x,x%3,-x) OVER w,lag(x,1,-x) OVER w
                FROM generate_series(1,1000) AS g(x)
                WINDOW w AS (PARTITION BY x/3 ORDER BY x)
                ORDER BY x")))))

(rove:deftest window-invalid-contexts
    (dolist (sql '("SELECT 1 WHERE row_number() OVER ()=1"
                   "SELECT sum(row_number() OVER ())"
                   "SELECT sum(rank() OVER ()) OVER ()"
                   "SELECT row_number() OVER (ORDER BY rank() OVER ())"
                   "SELECT 1 GROUP BY row_number() OVER ()"
                   "SELECT rank() OVER (w) WINDOW w AS (ROWS UNBOUNDED PRECEDING)"
                   "SELECT 1 WINDOW w AS (),w AS ()"))
      (rove:ok (signals-sqlstate-p (if (equal sql "SELECT sum(row_number() OVER ())") "42803" "42P20") (prepare-select (first (parse-statements sql)))) sql)))

(rove:deftest window-frame-inheritance-hint
    (dolist (case '(("SELECT count(*) OVER (w) WINDOW w AS (ROWS UNBOUNDED PRECEDING)"
                     "Omit the parentheses in this OVER clause.")
                    ("SELECT count(*) OVER w2 WINDOW w AS (ROWS UNBOUNDED PRECEDING), w2 AS (w)"
                     nil)
                    ("SELECT count(*) OVER (w ORDER BY 1) WINDOW w AS (ROWS UNBOUNDED PRECEDING)"
                     nil)))
      (destructuring-bind (sql hint) case
        (rove:ok (equal (handler-case (prepare-select (first (parse-statements sql)))
                          (pg-error (condition)
                            (list (pg-error-sqlstate condition)
                                  (pg-error-message condition)
                                  (pg-error-hint condition))))
                        (list "42P20" "cannot copy window \"w\" because it has a frame clause" hint))
                 sql))))

(rove:deftest window-array-results-are-owned
    (let ((rows (subquery-test-rows
                 "SELECT array_agg(d.x) OVER (ORDER BY d.x ROWS UNBOUNDED PRECEDING) FROM (SELECT 'a' AS x UNION ALL SELECT 'b' UNION ALL SELECT 'c') d ORDER BY d.x")))
      (rove:ok (equalp (mapcar (lambda (row) (sql-array-elements (first row))) rows)
                       '(#("a") #("a" "b") #("a" "b" "c"))))
      (setf (aref (sql-array-elements (caar (last rows))) 0) "changed")
      (rove:ok (equalp (sql-array-elements (caar rows)) #("a")))))

(rove:deftest window-stage-normalization-preserves-frame-identity
    (flet ((stages (sql)
             (window-plan-stages (prepare-select (first (parse-statements sql))))))
      (let ((merged (stages "SELECT sum(x) OVER (ORDER BY x ROWS UNBOUNDED PRECEDING), ntile(2) OVER (ORDER BY x) FROM generate_series(1,3) t(x)")))
        (rove:ok (= 1 (length merged)))
        (rove:ok (equal '(:sum :ntile) (mapcar (lambda (f) (getf f :kind))
                                               (getf (first merged) :functions))) "retains both window descriptors"))
      (rove:ok (= 2 (length (stages "SELECT sum(x) OVER (ORDER BY x ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW), ntile(2) OVER (ORDER BY x) FROM generate_series(1,3) t(x)")))
               "an explicit BETWEEN frame keeps its identity")
      (rove:ok (= 2 (length (stages "SELECT sum(x) OVER (ORDER BY x ROWS UNBOUNDED PRECEDING), ntile(2) OVER (ORDER BY x RANGE 1 PRECEDING) FROM generate_series(1,3) t(x)")))
               "retained offset distinguishes the normalized frame")
      (rove:ok (= 1 (length (stages "SELECT ntile(2) OVER (ORDER BY x RANGE 1 PRECEDING), rank() OVER (ORDER BY x RANGE BETWEEN 1 FOLLOWING AND UNBOUNDED FOLLOWING) FROM generate_series(1,3) t(x)")))
               "equivalent retained offsets can share the normalized frame")
      (rove:ok (= 1 (length (stages "SELECT ntile(2) OVER (ORDER BY x RANGE (1 + 0) PRECEDING), rank() OVER (ORDER BY x RANGE 1 PRECEDING) FROM generate_series(1,3) t(x)")))
               "constant arithmetic folds before retained offsets are compared")
      (rove:ok (= 2 (length (stages "SELECT sum(x) OVER a, ntile(2) OVER b FROM generate_series(1,3) t(x) WINDOW a AS (ORDER BY x), b AS (ORDER BY x)")))
               "distinct named clauses normalize independently")))

(rove:deftest window-view-deparse-preserves-frame-style
    (dolist (clause '("" "ROWS UNBOUNDED PRECEDING"
                      "ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW"
                      "ROWS CURRENT ROW" "RANGE CURRENT ROW" "RANGE UNBOUNDED PRECEDING" "RANGE 1 PRECEDING"
                      "RANGE BETWEEN 1 PRECEDING AND CURRENT ROW"))
      (let* ((specification (if (equal clause "") "ORDER BY x" (format nil "ORDER BY x ~a" clause)))
             (sql (format nil "SELECT sum(x) OVER (~a) FROM generate_series(1,3) t(x)" specification))
             (prepared (prepare-select (first (parse-statements sql))))
             (descriptor (first (getf prepared :windows)))
             (deparsed (render-view-window-call descriptor
                                                (lambda (expr)
                                                  (if (eq (first expr) :const)
                                                      (princ-to-string (second expr))
                                                      "x")))))
        (rove:ok (equal (format nil "sum(x) OVER (~a)" specification) deparsed) clause))))

(rove:deftest window-streaming-limit
    (dolist (frame '("ROWS UNBOUNDED PRECEDING" ""))
      (let* ((visited 0)
             (descriptor (list :kind (if (equal frame "") :row-number :sum)
                               :input '(:const 7 :type :int4 :typmod -1) :type :int8 :slot 0))
             (stage (list :partition nil :order nil :frame '(:rows :current)
                          :width 1 :functions (list descriptor))))
        (let ((iterator (make-window-plan-iterator
                         (make-sql-iterator (lambda () (incf visited) (values #() t)))
                         stage)))
          (unwind-protect (map-sql-iterator iterator (constantly :stop))
            (close-sql-iterator iterator)))
        (rove:ok (= visited 1) "a prefix/ranking consumer stops its source"))))

(cl-spec:defproperty window-projection-owns-sort-keys
    ((seed (range integer 0 65535)) (two-keys boolean))
  (:about make-window-stage-source)
  (:trials (:normal 40))
  ;; The input overwrites its row on each pull. Read both outputs before
  ;; checking either one, with projection slots in reverse key order.
  (let* ((row (vector nil nil))
         (index 0)
         (key (if (oddp seed) +null+ seed))
         (input (make-sql-iterator
                 (lambda ()
                   (when (< index 2)
                     (setf (svref row 0) (if (zerop index) key 42)
                           (svref row 1) (incf index))
                     (values row t)))))
         (stage (list :private-input-p t :width 5 :sort-required nil
                      :input-projection '((:col 2 :type :int4) (:col 1 :type :int4))
                      :partition (when two-keys '((:col 4 :type :int4)))
                      :order '(((:col 3 :type :int4)))))
         (reader (make-window-stage-source input stage)))
    (unwind-protect
         (let* ((first (sql-iterator-next reader))
                (second (sql-iterator-next reader)))
           (and (equalp (car first) (if two-keys (vector key 1) #(1)))
                (equalp (cdr first) (vector key 1 1 key +null+))
                (equalp (car second) (if two-keys #(42 2) #(2)))
                (equalp (cdr second) (vector 42 2 2 42 +null+))
                (null (sql-iterator-next reader))))
      (close-sql-iterator reader))))

(rove:deftest window-projection-owns-sort-keys-check
    (unit-check-property 'window-projection-owns-sort-keys))

(rove:deftest window-stages-transfer-private-rows
    (let* ((*backend* nil)
           (*datum-origin-capture* t)
           (sql "SELECT rank() OVER(ORDER BY i), rank() OVER(ORDER BY i DESC)
                 FROM generate_series(1,3) s(i)")
           (plan (query-plan-physical (plan-select-query (first (parse-statements sql)))))
           (outer (third plan))
           (inner (third outer))
           (keys (third inner)))
      (rove:ok (eq :window-input (first keys)))
      (rove:ok (getf (second inner) :private-input-p))
      (rove:ok (getf (second outer) :private-input-p))
      (let ((source (vector 42))
            (origins (vector :source)))
        (multiple-value-bind (row metadata)
            (window-input-with-origins source (second keys) origins (fourth keys))
          (setf (svref source 0) 99 (svref origins 0) nil)
          (rove:ok (equalp row (vector 42 42 +null+ +null+)))
          (rove:ok (equalp metadata #(:source :source nil nil)))
          ;; Observe decoration before any sort can detach the payload.
          (dolist (node (list inner outer nil))
            (let* ((stage (copy-list (second (or node inner))))
                   (input (make-sql-iterator (lambda () (values row t metadata))))
                   (private-p (not (null node))))
              ;; A direct scan still supplies borrowed rows.
              (unless node (setf (getf stage :private-input-p) nil))
              (setf (getf stage :sort-required) nil)
              (let ((iterator (make-window-stage-source input stage)))
                (unwind-protect
                     (multiple-value-bind (item present item-origins) (sql-iterator-next iterator)
                       (rove:ok (and present (equalp (car item) #(42))))
                       (rove:ok (and (equalp (cdr item) row) (eq private-p (eq (cdr item) row))))
                       (rove:ok (and (equalp item-origins metadata)
                                     (eq private-p (eq item-origins metadata)))))
                  (close-sql-iterator iterator)))))))))

(cl-spec:defproperty relative-window-prefix-replay
    ((back (range integer 0 4)) (ahead (range integer 1 4)))
  (:about make-window-plan-iterator)
  (:trials (:normal 12))
  (loop for spill-p in '(nil t)
        always
        (let* ((*backend* nil)
               (*query-temp-directory* (uiop:temporary-directory))
               (*query-work-memory-bytes* 8192)
               (*query-temp-file-limit-bytes* (unless spill-p 0))
               (*statement-resource-usage* (make-statement-resource-usage))
               (index 0)
               (input (make-sql-iterator
                       (lambda ()
                         (when (< index 160)
                           (incf index)
                           ;; A late peer group forces spill after several trims.
                           (values (vector index (if spill-p (min 80 index) index)) t)))))
               (stage (list :partition nil :order '(((:col 2 :type :int4)))
                            :sort-required nil :width 4 :frame '(:range :current)
                            :functions
                            `((:kind :lead :slot 2 :type :int4
                               :input ((:col 1 :type :int4) (:const ,(- back) :type :int4)))
                              (:kind :lead :slot 3 :type :int4
                               :input ((:col 1 :type :int4) (:const ,ahead :type :int4))))))
               (reader (make-window-plan-iterator input stage)))
          (with-query-temp-files ()
                                 (unwind-protect
                                      (and (loop for i from 1 to 160
                                                 for row = (sql-iterator-next reader)
                                                 always (and (or (/= i 70) (zerop (statement-resource-usage-spill-written-bytes *statement-resource-usage*)))
                                                             row (= i (aref row 0))
                                                             (eql (if (> i back) (- i back) +null+) (aref row 2))
                                                             (eql (if (<= (+ i ahead) 160) (+ i ahead) +null+) (aref row 3))))
                                           (not (nth-value 1 (sql-iterator-next reader)))
                                           (eq spill-p (plusp (statement-resource-usage-spill-written-bytes *statement-resource-usage*))))
                                   (close-sql-iterator reader))))))

(rove:deftest relative-window-prefix-replay-check
    (unit-check-property 'relative-window-prefix-replay))

(cl-spec:defproperty sorted-window-index-replay
    ((distance (range integer 1 11)))
  (:about make-window-plan-iterator)
  (:trials (:normal 6))
  ;; The 64 kB sort holds all 600 decorated rows in one compact run.
  ;; Replaying expanded rows would exceed the zero temp-file allowance.
  (loop for spill-p in '(nil t)
        always
        (let* ((*backend* nil)
               (*datum-origin-capture* nil)
               (*query-temp-directory* (uiop:temporary-directory))
               (*query-work-memory-bytes* (if spill-p 8192 65536))
               (*query-temp-file-limit-bytes* (unless spill-p 0))
               (*statement-resource-usage* (make-statement-resource-usage))
               (left 600)
               (input (make-sql-iterator
                       (lambda ()
                         (when (plusp left)
                           (let ((value (prog1 left (decf left))))
                             (values (vector value (if (oddp value) distance (- distance)))
                                     t nil nil (vector 7)))))))
               (stage '(:partition nil :order (((:col 1 :type :int4))) :sort-required t
                        :width 4 :frame (:range :current)
                        :functions ((:kind :lead :slot 2 :type :int4
                                     :input ((:col 1 :type :int4) (:col 2 :type :int4)))
                                    (:kind :lag :slot 3 :type :int4
                                     :input ((:col 1 :type :int4) (:col 2 :type :int4))))))
               (reader (make-window-plan-iterator input stage)))
          (flet ((expected (n) (if (<= 1 n 600) n +null+)))
            (with-query-temp-files ()
                                   (unwind-protect
                                        (and (loop for i from 1 to 600
                                                   for offset = (if (oddp i) distance (- distance))
                                                   always
                                                   (multiple-value-bind (row present origins toast presence) (sql-iterator-next reader)
                                                     (declare (ignore origins toast))
                                                     (and present (equalp presence #(7))
                                                          (equalp row (vector i offset (expected (+ i offset)) (expected (- i offset))))
                                                          ;; Later backward lookups must see the stored input.
                                                          (progn (setf (svref row 0) -1 (svref presence 0) 99) t))))
                                             (not (nth-value 1 (sql-iterator-next reader)))
                                             (eq spill-p (plusp (statement-resource-usage-spill-written-bytes *statement-resource-usage*))))
                                     (close-sql-iterator reader)))))))

(rove:deftest sorted-window-index-replay-check
    (unit-check-property 'sorted-window-index-replay))

(cl-spec:defproperty sorted-window-partition-slices
    ((size (range integer 140 175)))
  (:about make-window-partition-store-reader)
  (:trials (:normal 5))
  (let* ((*backend* nil)
         (*datum-origin-capture* nil)
         (*query-temp-directory* (uiop:temporary-directory))
         (*query-work-memory-bytes* 65536)
         (*query-temp-file-limit-bytes* 0)
         (*statement-resource-usage* (make-statement-resource-usage))
         (left (* 4 size))
         (input (make-sql-iterator
                 (lambda ()
                   (when (plusp left)
                     (let ((i (decf left)))
                       (values (vector (mod i 2) (mod (floor i 2) 2) i) t nil nil (vector 7)))))))
         (stage '(:partition ((:col 1 :type :int4) (:col 2 :type :int4)) :width 4))
         (cursor (cons nil 0))
         (source (make-window-stage-source input stage nil cursor))
         (next (make-window-partition-store-reader source 2 :indexed-p t :lazy-p t :sorted-index cursor)))
    (with-query-temp-files ()
                           (unwind-protect
                                (and
                                 (loop for group below 4
                                       for expected = (vector (floor group 2) (mod group 2))
                                       always
                                       (multiple-value-bind (store key) (funcall next)
                                         (unwind-protect
                                              (let* ((a (make-window-partition-reader store :mode :lookup))
                                                     (b (make-window-partition-reader store :mode :lookup))
                                                     (output (make-window-partition-reader store :mode :output))
                                                     (first (sql-iterator-next a))
                                                     (saved (copy-seq (cdr first))))
                                                (multiple-value-bind (owned present origins toast presence) (sql-iterator-next output)
                                                  (declare (ignore origins toast))
                                                  (setf (svref (cdr owned) 2) -1 (svref presence 0) 99)
                                                  (and present (query-replay-store-fetch-entry store)
                                                       (equalp key expected) (equalp (car first) key)
                                                       (= size (query-row-spool-count (query-replay-store-spool store)))
                                                       (loop repeat size
                                                             always (multiple-value-bind (item found o buffers p) (sql-iterator-next b)
                                                                      (declare (ignore o buffers))
                                                                      (and found (equalp p #(7)) (equalp (car item) expected)
                                                                           (not (minusp (svref (cdr item) 2))))))
                                                       (not (nth-value 1 (sql-iterator-next b)))
                                                       (equalp (cdr first) saved)
                                                       (= -1 (svref (cdr owned) 2)))))
                                           (close-query-replay-store store))))
                                 (null (funcall next)))
                             (close-sql-iterator source)))))

(cl-spec:defproperty resident-window-partition-ownership
    ((size (range integer 1 32)))
  (:about make-window-partition-store-reader)
  (:trials (:normal 12))
  (let* ((*backend* nil)
         (*datum-origin-capture* nil)
         (*query-work-memory-bytes* 4194304)
         (*query-temp-file-limit-bytes* 0)
         (left (* 2 size))
         (input (make-sql-iterator
                 (lambda ()
                   (when (plusp left)
                     (let ((i (decf left)))
                       (values (vector (if (oddp i) +null+ 1) i (copy-seq "abc"))
                               t nil nil (vector 7)))))))
         (stage '(:partition ((:col 1 :type :int4)) :order (((:col 2 :type :int4))) :width 4))
         (cursor (cons nil 0))
         (source (make-window-stage-source input stage nil cursor))
         (next (make-window-partition-store-reader source 1 :sorted-index cursor)))
    (labels ((check-row (output lookup reader expected index)
               (multiple-value-bind (item present origins toast presence) (sql-iterator-next output)
                 (declare (ignore origins toast))
                 (when present
                   (setf (char (aref (cdr item) 2) 0) #\x (aref presence 0) 99)
                   (multiple-value-bind (copy found o buffers p) (sql-iterator-next lookup)
                     (declare (ignore o buffers))
                     (when found
                       (setf (char (aref (cdr copy) 2) 1) #\y)
                       (and (equalp p #(7))
                            (equalp (cdr (sql-iterator-next reader))
                                    (vector expected index "abc" +null+))))))))
             (check-partition (store expected parity)
               (let ((output (make-window-partition-reader store :mode :output))
                     (lookup (make-window-partition-reader store :mode :lookup)))
                 (multiple-value-bind (reader seek) (make-window-partition-reader store :bookmark-p t)
                   (let ((start (funcall seek)))
                     (and (simple-vector-p (query-replay-store-memory-rows store))
                          (loop for i below size
                                always (check-row output lookup reader expected (+ (* 2 i) parity)))
                          (not (nth-value 1 (sql-iterator-next reader)))
                          (progn (funcall seek start)
                                 (= parity (aref (cdr (sql-iterator-next reader)) 1)))))))))
      (with-query-temp-files ()
                             (unwind-protect
                                  (and (loop for parity below 2 for expected in (list 1 +null+)
                                             always (multiple-value-bind (store key) (funcall next)
                                                      (unwind-protect
                                                           (and (eql expected (svref key 0))
                                                                (check-partition store expected parity))
                                                        (close-query-replay-store store))))
                                       (null (funcall next)))
                               (close-sql-iterator source))))))

(rove:deftest singleton-window-partition-needs-no-comparison
    (let* ((*backend* nil)
           (*datum-origin-capture* nil)
           (key (make-sql-record :fields '(("j" :json)) :values (vector "{}")))
           (row (vector key 1))
           (input (make-sql-iterator (lambda () (when row (values (shiftf row nil) t)))))
           (stage '(:partition ((:col 1 :type :record)) :order (((:col 2 :type :int4))) :width 3))
           (cursor (cons nil 0))
           (source (make-window-stage-source input stage nil cursor))
           (next (make-window-partition-store-reader source 1 :sorted-index cursor)))
      (with-query-temp-files ()
                             (unwind-protect
                                  (let ((store (funcall next)))
                                    (unwind-protect
                                         (rove:ok (= 1 (length (query-replay-store-memory-rows store))))
                                      (close-query-replay-store store)))
                               (close-sql-iterator source)))))

(cl-spec:defproperty resident-relative-partition-slide
    ((size (range integer 2 19)) (distance (range integer 1 4)))
  (:about make-window-frame-output)
  (:trials (:normal 16))
  (let* ((*backend* nil)
         (*datum-origin-capture* nil)
         (*query-work-memory-bytes* 4194304)
         (lengths (list size 1 (1+ size)))
         (rows (loop for count in lengths for group from 0
                     append (loop for i below count collect (vector group i "payload"))))
         (input (make-sql-iterator (lambda () (when rows (values (pop rows) t)))))
         (functions `((:kind :lead :slot 3 :type :int4
                       :input ((:col 2 :type :int4) (:const ,distance :type :int4)))))
         (stage (list :partition '((:col 1 :type :int4)) :order '(((:col 2 :type :int4)))
                      :functions functions :width 4))
         (cursor (cons nil 0))
         (source (make-window-stage-source input stage nil cursor))
         (next (make-window-partition-store-reader source 1 :indexed-p t :lazy-p t :sorted-index cursor)))
    (with-query-temp-files ()
                           (unwind-protect
                                (multiple-value-bind (store key slide) (funcall next)
                                  (declare (ignore key))
                                  (unwind-protect
                                       (multiple-value-bind (output bookmark advance)
                                           (make-window-frame-output store slide functions nil nil nil)
                                         (declare (ignore bookmark))
                                         (let ((project (funcall (make-window-row-value-binder store nil nil nil)
                                                                 (first functions) nil 0)))
                                           (and advance (simple-vector-p (query-replay-store-memory-rows store))
                                                (loop for count in lengths for group from 0
                                                      always (and (or (zerop group) (funcall advance))
                                                                  (= count (query-row-spool-count (query-replay-store-spool store)))
                                                                  (loop for i below count
                                                                        for item = (sql-iterator-next output)
                                                                        for target = (+ i distance)
                                                                        do (funcall project item nil nil i nil)
                                                                        always (equalp (cdr item)
                                                                                       (vector group i "payload" (if (< target count) target +null+))))
                                                                  (not (nth-value 1 (sql-iterator-next output)))))
                                                (not (funcall advance)))))
                                    (close-query-replay-store store)))
                             (close-sql-iterator source)))))

(rove:deftest sorted-window-partition-slices-check
    (unit-check-property 'sorted-window-partition-slices)
  (unit-check-property 'resident-window-partition-ownership)
  (unit-check-property 'resident-relative-partition-slide))

(cl-spec:defproperty mixed-window-prefix-replay
    ((peers (range integer 2 5)) (back (range integer 1 4)))
  (:about make-window-plan-iterator)
  (:trials (:normal 12))
  (let* ((*backend* nil)
         (*query-temp-directory* (uiop:temporary-directory))
         (*query-work-memory-bytes* 16384)
         (*query-temp-file-limit-bytes* 0)
         (index 0)
         (input (make-sql-iterator
                 (lambda ()
                   (when (< index 160)
                     (let ((key (floor index peers)))
                       (values (vector (incf index) key) t))))))
         (stage (list :partition nil :order '(((:col 2 :type :int4)))
                      :sort-required nil :width 5 :frame '(:range :current)
                      :functions
                      `((:kind :lag :slot 2 :type :int4
                         :input ((:col 1 :type :int4) (:const ,back :type :int4)))
                        (:kind :rank :slot 3 :type :int8)
                        (:kind :sum :slot 4 :type :int8 :input (:col 1 :type :int4)))))
         (reader (make-window-plan-iterator input stage)))
    (with-query-temp-files ()
                           (unwind-protect
                                (and (loop for i from 1 to 160
                                           for row = (sql-iterator-next reader)
                                           for start = (* peers (floor (1- i) peers))
                                           for end = (min 160 (+ start peers))
                                           always (and (eql (if (> i back) (- i back) +null+) (aref row 2))
                                                       (= (1+ start) (aref row 3))
                                                       (= (/ (* end (1+ end)) 2) (aref row 4))))
                                     (not (nth-value 1 (sql-iterator-next reader))))
                             (close-sql-iterator reader)))))

(rove:deftest mixed-window-prefix-replay-check
    (unit-check-property 'mixed-window-prefix-replay))

(cl-spec:defproperty forward-null-skipping-replay
    ((gap (range integer 2 6)) (ahead (range integer 1 4)))
  (:about make-window-plan-iterator)
  (:trials (:normal 12))
  (let* ((*backend* nil)
         (*query-temp-directory* (uiop:temporary-directory))
         (*query-work-memory-bytes* 32768)
         (*query-temp-file-limit-bytes* 0)
         (index 0)
         (input (make-sql-iterator
                 (lambda ()
                   (when (< index 192)
                     (incf index)
                     (values (vector index (if (zerop (mod index gap)) index +null+)) t)))))
         (stage (list :partition nil :order nil :width 5 :frame '(:range :current)
                      :functions
                      `((:kind :lag :slot 2 :type :int4 :input ((:col 1 :type :int4)))
                        (:kind :lead :slot 3 :type :int4 :null-treatment :ignore
                         :input ((:col 2 :type :int4) (:const ,ahead :type :int4)))
                        (:kind :lag :slot 4 :type :int4 :null-treatment :ignore
                         :input ((:col 2 :type :int4) (:const ,(- ahead) :type :int4))))))
         (reader (make-window-plan-iterator input stage)))
    (with-query-temp-files ()
                           (unwind-protect
                                (and (loop for i from 1 to 192
                                           for row = (sql-iterator-next reader)
                                           for target = (* gap (+ (floor i gap) ahead))
                                           for expected = (if (<= target 192) target +null+)
                                           always (and row (= i (aref row 0))
                                                       (eql (if (= i 1) +null+ (1- i)) (aref row 2))
                                                       (eql expected (aref row 3))
                                                       (eql expected (aref row 4))))
                                     (not (nth-value 1 (sql-iterator-next reader))))
                             (close-sql-iterator reader)))))

(rove:deftest forward-null-skipping-replay-check
    (unit-check-property 'forward-null-skipping-replay))

(rove:deftest backward-null-skipping-retains-partition-head
    (let ((*query-temp-directory* (uiop:temporary-directory))
          (*query-work-memory-bytes* 8192))
      ;; The last output still needs the first row across a long null run.
      (rove:ok
       (equal '((1 1))
              (subquery-test-rows
               "SELECT lag(CASE WHEN i=1 THEN i END) IGNORE NULLS OVER w,
                       lead(CASE WHEN i=1 THEN i END,-1) IGNORE NULLS OVER w
                  FROM generate_series(1,192) AS s(i)
                WINDOW w AS (ORDER BY i) ORDER BY i DESC LIMIT 1")))))

(cl-spec:defproperty backward-window-history-matches-prefix
    ((distance (range integer 1 7)) (gap (range integer 2 6)))
  (:about make-window-history-iterator)
  (:trials (:normal 24))
  (let* ((*backend* nil)
         (*datum-origin-capture* nil)
         (*query-work-memory-bytes* 65536)
         (index 60)
         (input (make-sql-iterator
                 (lambda ()
                   (when (plusp index)
                     (let ((i (decf index)))
                       (values (vector (floor i 15) i (if (zerop (mod i gap)) i +null+)) t))))))
         (functions `((:kind :lag :slot 3 :input ((:col 3 :type :int4) (:const ,distance :type :int4)
                                                                       (:const -1 :type :int4)))
                      (:kind :lead :slot 4 :null-treatment :ignore
                       :input ((:col 3 :type :int4) (:const ,(- distance) :type :int4)
                                                    (:const -1 :type :int4)))))
         (stage (list :partition '((:col 1 :type :int4)) :order '(((:col 2 :type :int4)))
                      :sort-required t :width 5 :frame '(:range :current) :functions functions))
         (reader (make-window-history-iterator input stage functions)))
    (unwind-protect
         (and reader
              (loop with prior = nil
                    for i below 60
                    for row = (sql-iterator-next reader)
                    when (zerop (mod i 15)) do (setf prior nil)
                      always (and row (= (aref row 1) i)
                                  (eql (aref row 3) (or (nth (1- distance) prior) -1))
                                  (eql (aref row 4) (or (nth (1- distance) (remove +null+ prior)) -1))
                                  (push (aref row 2) prior)))
              (not (nth-value 1 (sql-iterator-next reader))))
      (close-sql-iterator (or reader input)))))

(rove:deftest backward-window-history-check
    (unit-check-property 'backward-window-history-matches-prefix)
  (dolist (function '((:kind :lag :input ((:col 1 :type :varchar)))
                      (:kind :lead :input ((:col 1 :type :int4)))
                      (:kind :lag :input ((:col 1 :type :int4) (:col 2 :type :int4)))))
    (rove:ok (null (bind-window-history function 65536))))
  (let* ((function '(:kind :lag :slot 1 :input ((:col 1 :type :varchar :typmod 131))
                     :null-treatment :ignore))
         (project (bind-window-history function 65536))
         (value (copy-seq "before"))
         (row (vector +null+ nil)))
    (rove:ok (null (bind-window-history function 100)))
    (funcall project (vector value nil) t)
    (setf (char value 0) #\X)
    (funcall project row nil)
    (rove:ok (equal "before" (aref row 1)))
    (setf (char (aref row 1) 0) #\Y)
    (funcall project row nil)
    (rove:ok (equal "before" (aref row 1)))))

(rove:deftest relative-windows-pull-only-through-target
    (dolist (case '((:lead 2 7) (:lag 1 -1)))
      (destructuring-bind (kind expected-pulls expected-value) case
        (let* ((pulls 0)
               (descriptor (list :kind kind :slot 0 :type :int4
                                 :input (list '(:const 7 :type :int4 :typmod -1)
                                              '(:const 1 :type :int4 :typmod -1)
                                              '(:const -1 :type :int4 :typmod -1))))
               (stage (list :partition nil :order nil :frame '(:range :current)
                            :width 1 :functions (list descriptor)))
               (iterator (make-window-plan-iterator
                          (make-sql-iterator (lambda () (incf pulls) (values #() t)))
                          stage)))
          (unwind-protect
               (progn
                 (rove:ok (equalp (sql-iterator-next iterator) (vector expected-value)))
                 (rove:ok (= pulls expected-pulls)))
            (close-sql-iterator iterator))))))

(rove:deftest frame-value-windows-pull-only-as-needed
    (dolist (case '((:first-value (:range :current) 1 7)
                    (:nth-value (:rows :current :current) 3 :null)
                    (:last-value (:rows :unbounded-following) 9 7)))
      (destructuring-bind (kind frame expected-pulls expected-value) case
        (let* ((pulls 0)
               (descriptor (list :kind kind :slot 0 :type :int4
                                 :input (cons '(:const 7 :type :int4 :typmod -1)
                                              (when (eq kind :nth-value)
                                                (list '(:const 3 :type :int4 :typmod -1))))))
               (stage (list :partition nil :order nil :frame frame :width 1
                            :functions (list descriptor)))
               (iterator (make-window-plan-iterator
                          (make-sql-iterator
                           (lambda () (when (<= (incf pulls) 8) (values #() t))))
                          stage)))
          (unwind-protect
               (progn
                 (rove:ok (equalp (sql-iterator-next iterator)
                                  (vector (if (eq expected-value :null) +null+ expected-value))))
                 (rove:ok (= pulls expected-pulls)))
            (close-sql-iterator iterator))))))

(rove:deftest window-nullness-cache-spills-and-skips-known-rows
    (let ((*query-temp-directory* (uiop:temporary-directory))
          (*query-temp-file-limit-bytes* nil))
      (with-query-temp-files
        (let ((cache (make-query-match-map 2))
              (rows (vector +null+ 10 +null+ 20))
              (fetched nil)
              (evaluated nil)
              (path nil))
          (flet ((fetch (index)
                   (push index fetched)
                   (when (< index (length rows)) (values index t)))
                 (eval-row (index origins presence)
                   (declare (ignore origins presence))
                   (push index evaluated)
                   (aref rows index)))
            (unwind-protect
                 (progn
                   (rove:ok (= 20 (scan-window-nonnull-values cache 0 1 2 #'fetch nil #'eval-row)))
                   (rove:ok (equal fetched '(3 2 1 0)))
                   (rove:ok (equal evaluated fetched))
                   (setf path (query-match-map-pathname cache) fetched nil evaluated nil)
                   (rove:ok (probe-file path))
                   (rove:ok (= 20 (scan-window-nonnull-values cache 0 1 2 #'fetch nil #'eval-row)))
                   (rove:ok (equal fetched '(3)))
                   (rove:ok (equal evaluated '(3))))
              (close-query-match-map cache)
              (when path (delete-query-temp-file path))))
          (rove:ok (not (probe-file path)))))))

(cl-spec:defproperty window-lookup-crosses-partitions
    ((size (range integer 1 16)) (lazy boolean))
  (:about make-window-partition-store-reader)
  (:trials (:normal 24))
  (let* ((*datum-origin-capture* nil)
         (*query-work-memory-bytes* 65536)
         (index 0)
         (source (make-sql-iterator
                  (lambda ()
                    (when (< index (* 3 size))
                      (values (cons (vector (floor index size)) (vector (write-to-string index))) t
                              nil nil (vector (incf index)))))))
         (next (make-window-partition-store-reader source 1 :indexed-p t :lazy-p lazy)))
    (flet ((check (reader i)
             (multiple-value-bind (item present origins toast presence) (sql-iterator-next reader)
               (declare (ignore origins toast))
               (and present (= (floor i size) (svref (car item) 0))
                    (= (1+ i) (svref presence 0))
                    (= i (parse-integer (svref (cdr item) 0)))
                    (setf (char (svref (cdr item) 0) 0) #\x)))))
      (unwind-protect
           (and (loop for group below 3
                      for begin = (* group size)
                      for store = (funcall next)
                      always
                      (unwind-protect
                           (multiple-value-bind (reader seek)
                               (make-window-partition-reader store :bookmark-p t :mode :lookup)
                             (let ((start (funcall seek)))
                               (and (loop for i from begin repeat size always (check reader i))
                                    (null (sql-iterator-next reader))
                                    (progn (funcall seek start) (check reader begin)))))
                        (close-query-replay-store store)))
                (null (funcall next)))
        (close-sql-iterator source)))))

(rove:deftest window-lookup-sealing
    (unit-check-property 'window-lookup-crosses-partitions)
  (let ((lead '(:kind :lead :input ((:col 1) (:col 2))))
        (sum '(:kind :sum :input (:col 1)))
        (frame '(:range :current)))
    (rove:ok (window-can-seal-before-lookup-p (list lead sum) frame nil))
    (rove:ok (not (window-can-seal-before-lookup-p (list lead sum) frame '((:col 1)))))
    (rove:ok (not (window-can-seal-before-lookup-p (list lead) frame nil)))
    (dolist (fn '((:kind :lead :input ((:col 1) (:col 2) (:call volatile)))
                  (:kind :lag :input ((:col 1) (:call divide)))
                  (:kind :nth-value :input ((:col 1) (:const 0)))
                  (:kind :rank :null-treatment :ignore)))
      (rove:ok (not (window-can-seal-before-lookup-p (list fn sum) frame nil))))))

(rove:deftest window-partition-transfers-only-private-scalar-rows
    (let* ((*query-work-memory-bytes* 65536)
           (*datum-origin-capture* nil)
           (scalar (cons (vector 1) (vector 2 +null+)))
           (text (copy-seq "abc"))
           (rows (list scalar (cons (vector text) (vector 3)) (cons (vector 4) (vector text))))
           (presence (vector 7))
           (source (make-sql-iterator (lambda () (when rows (values (pop rows) t nil nil presence)))))
           (store (funcall (make-window-partition-store-reader source 0))))
      (unwind-protect
           (let ((borrowed (make-query-replay-reader store :values-only-p t :borrow-memory-p t))
                 (output (make-query-replay-reader store)))
             (setf (char text 0) #\z (svref presence 0) 9)
             (rove:ok (eq scalar (sql-iterator-next borrowed)))
             (multiple-value-bind (row present origins toast metadata) (sql-iterator-next output)
               (declare (ignore origins toast))
               (rove:ok (and present (equalp metadata #(7))))
               (setf (svref (cdr row) 0) 8)
               (rove:ok (= 2 (svref (cdr scalar) 0))))
             (rove:ok (string= "abc" (svref (car (sql-iterator-next borrowed)) 0)))
             (rove:ok (string= "abc" (svref (cdr (sql-iterator-next borrowed)) 0))))
        (close-query-replay-store store)
        (close-sql-iterator source))))

(rove:deftest flat-window-partition-replays-private-rows-and-falls-back
    (let ((*query-temp-directory* (uiop:temporary-directory))
          (*query-work-memory-bytes* 65536)
          (*datum-origin-capture* nil))
      (dolist (mode '(:small :exact :packed :prefix :late :overflow :queues :many-queues :unsupported))
        (let ((size (case mode (:small 31) (:exact 32) (:packed 33) (:overflow 2400) ((:queues :unsupported) 1250) (t 90)))
              (index 0))
          (labels ((value (i)
                     (cond ((and (eq mode :prefix) (= i 4)) "early")
                           ((and (eq mode :late) (= i 66)) "late")
                           ((zerop (mod i 3)) +null+)
                           (t (- i))))
                   (source ()
                     (when (< index size)
                       (let ((i index))
                         (incf index)
                         (values (cons (vector 1 i) (vector (value i) +null+))
                                 t nil nil (vector i))))))
            (with-query-temp-files ()
                                   (let* ((input (make-sql-iterator #'source))
                                          (store (funcall (make-window-partition-store-reader
                                                           input 1 :moving-functions (case mode
                                                                                       (:many-queues (make-list 74 :initial-element '(:kind :min :input (:col 1 :type :int4))))
                                                                                       (:queues '((:kind :min :input (:col 1 :type :int4)) (:kind :max :input (:col 1 :type :int4))))
                                                                                       (:unsupported '((:kind :min :input (:col 1 :type :text)) (:kind :max :input (:col 1 :type :text))))))))
                                          (spool (query-replay-store-spool store)))
                                     (unwind-protect
                                          (progn
                                            (rove:ok (= index size (query-row-spool-count spool)))
                                            (rove:ok (eq (not (null (member mode '(:exact :packed :unsupported)))) (not (null (query-replay-store-fetch-entry store)))))
                                            (rove:ok (eq (not (null (member mode '(:overflow :queues :many-queues)))) (not (null (query-row-spool-pathname spool)))))
                                            (rove:ok (<= (query-row-spool-memory-bytes spool) 65536))
                                            (dotimes (pass 2)
                                              (let ((reader (make-window-partition-reader store :mode :output)))
                                                (rove:ok
                                                 (loop for i below size
                                                       always (multiple-value-bind (row present origins toast presence)
                                                                  (sql-iterator-next reader)
                                                                (declare (ignore toast origins))
                                                                (and present (equalp (car row) (vector 1 i))
                                                                     (equalp (cdr row) (vector (value i) +null+))
                                                                     (equalp presence (vector i))
                                                                     (setf (svref (cdr row) 0) :changed (svref presence 0) :changed)))))
                                                (rove:ng (nth-value 1 (sql-iterator-next reader))))))
                                       (close-query-replay-store store)
                                       (close-sql-iterator input)))))))))

(rove:deftest lazy-window-readers-survive-partition-spill
    (let* ((*backend* nil)
           (*query-temp-directory* (uiop:temporary-directory))
           (*query-work-memory-bytes* 4096)
           (*datum-origin-capture* nil)
           (scalar (cons (vector 1) (vector 5 +null+)))
           (text (copy-seq "abc"))
           (presence (vector 7))
           (rows (list scalar (cons (vector 2) (vector text))
                       (cons (vector 3) (vector (make-string 12000 :initial-element #\x)))))
           (source (make-sql-iterator (lambda () (when rows (values (pop rows) t nil nil presence))))))
      (unwind-protect
           (with-query-temp-files ()
                                  (let* ((store (funcall (make-window-partition-store-reader source 0 :lazy-p t)))
                                         (spool (query-replay-store-spool store)))
                                    (unwind-protect
                                         (multiple-value-bind (output seek)
                                             (make-window-partition-reader store :mode :output :bookmark-p t)
                                           (let* ((lookup (make-window-partition-reader store))
                                                  (start (funcall seek))
                                                  (first (sql-iterator-next lookup))
                                                  (projected (sql-iterator-next output)))
                                             (rove:ok (eq first scalar))
                                             (setf (svref (cdr projected) 1) 42)
                                             (let ((second (sql-iterator-next lookup)))
                                               (setf (char text 0) #\z (char (svref (cdr second) 0) 1) #\y)
                                               (rove:ok (string= "abc" (svref (cdr (sql-iterator-next output)) 0))))
                                             (rove:ok (null (query-row-spool-pathname spool)))
                                             (setf (svref presence 0) 9)
                                             (sql-iterator-next lookup)
                                             (rove:ok (query-row-spool-pathname spool))
                                             (rove:ok (eq +null+ (svref (cdr first) 1)))
                                             (funcall seek start)
                                             (multiple-value-bind (row present origins toast metadata) (sql-iterator-next output)
                                               (declare (ignore origins toast))
                                               (rove:ok (and present (equalp metadata #(7)) (equalp row first))))))
                                      (close-query-replay-store store))))
        (close-sql-iterator source))))

(rove:deftest window-relative-lookup-revisits-mutable-values-after-spill
    (let* ((*backend* nil)
           (*query-temp-directory* (uiop:temporary-directory))
           (*query-work-memory-bytes* 4096)
           (*datum-origin-capture* nil)
           (rows (list "first" "second" (make-string 12000 :initial-element #\x)))
           (source (make-sql-iterator
                    (lambda ()
                      (when rows (values (cons #() (vector (pop rows))) t nil nil #(1))))))
           (functions '((:kind :lead :slot 1 :type :text
                         :input ((:col 1 :type :text) (:col 3 :type :int4))))))
      (unwind-protect
           (with-query-temp-files ()
                                  (let* ((store (funcall (make-window-partition-store-reader source 0 :lazy-p t :indexed-p t)))
                                         (spool (query-replay-store-spool store)))
                                    (unwind-protect
                                         (let ((project (first (make-window-row-projectors store functions nil nil nil nil nil))))
                                           (flet ((lookup (offset)
                                                    (let ((item (cons #() (vector "first" +null+ offset))))
                                                      (funcall project item nil #(1) 0 nil)
                                                      (svref (cdr item) 1))))
                                             (let ((value (lookup 1)))
                                               (rove:ok (string= "second" value))
                                               (setf (char value 0) #\z))
                                             (rove:ok (null (query-row-spool-pathname spool)))
                                             (rove:ok (= 12000 (length (lookup 2))))
                                             (rove:ok (query-row-spool-pathname spool))
                                             (rove:ok (string= "second" (lookup 1)))
                                             (rove:ok (eq +null+ (lookup +null+)))))
                                      (close-query-replay-store store))))
        (close-sql-iterator source))))

(rove:deftest window-partition-bookmarks-preserve-owned-output
    (let* ((*query-work-memory-bytes* 65536)
           (*datum-origin-capture* nil)
           (rows (list (cons (vector 1) (vector 5))
                       (cons (vector 2) (vector (copy-seq "abc")))))
           (source (make-sql-iterator
                    (lambda () (when rows (values (pop rows) t nil nil (vector 7))))))
           (store (funcall (make-window-partition-store-reader source 0))))
      (unwind-protect
           (multiple-value-bind (scan mark) (make-window-partition-reader store :bookmark-p t)
             (multiple-value-bind (output seek)
                 (make-window-partition-reader store :mode :output :bookmark-p t)
               (let ((projected (sql-iterator-next output))
                     (stored (sql-iterator-next scan)))
                 (rove:ok (eq (car projected) (car stored)))
                 (setf (svref (cdr projected) 0) 99)
                 (rove:ok (= 5 (svref (cdr stored) 0))))
               (let ((second (funcall mark)))
                 (funcall seek second)
                 (multiple-value-bind (item present origins toast presence) (sql-iterator-next output)
                   (declare (ignore origins toast))
                   (rove:ok (and present (equalp (car item) #(2))))
                   (setf (char (svref (cdr item) 0) 0) #\z (svref presence 0) 8))
                 (rove:ok (string= "abc" (svref (cdr (sql-iterator-next scan)) 0)))
                 (funcall seek second)
                 (rove:ok (equalp #(7) (nth-value 4 (sql-iterator-next output))))
                 (rove:ok (not (nth-value 1 (sql-iterator-next output)))))))
        (close-query-replay-store store)
        (close-sql-iterator source))))

(rove:deftest window-projection-isolates-aggregate-results-between-peers
    (let* ((array (make-sql-array :element-type-id :int4 :elements (vector 1 2)
                                  :dimensions '(2) :lower-bounds '(1)))
           (results (vector array))
           (functions '((:kind :array-agg :slot 1)))
           (first (vector 7 +null+))
           (second (vector 8 +null+)))
      (rove:ok (eq first (window-project-row first functions results 1 1 1)))
      (setf (aref (sql-array-elements (aref first 1)) 0) 99)
      (window-project-row second functions results 2 1 1)
      (rove:ok (equalp #(1 2) (sql-array-elements (aref second 1))))
      (rove:ok (equalp #(99 2) (sql-array-elements (aref first 1))))))

(rove:deftest window-spilled-array-prefix
    (let* ((directory (merge-pathnames
                       (format nil "pg-window-spill-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*query-work-memory-bytes* 128))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (rove:ok
              (equalp (mapcar (lambda (row) (sql-array-elements (first row)))
                              (subquery-test-rows
                               "SELECT array_agg(d.x) OVER (ORDER BY d.x) FROM (SELECT 'b' AS x UNION ALL SELECT 'a' UNION ALL SELECT 'b') d ORDER BY d.x"))
                      '(#("a") #("a" "b" "b") #("a" "b" "b"))))
             (rove:ok
              (equalp (mapcar (lambda (row) (sql-array-elements (first row)))
                              (subquery-test-rows
                               "SELECT array_agg(ARRAY[i,i+1]) OVER (ORDER BY i) FROM generate_series(1,4) v(i) ORDER BY i"))
                      '(#(1 2) #(1 2 2 3) #(1 2 2 3 3 4) #(1 2 2 3 3 4 4 5))))
             (rove:ok (null (uiop:directory-files directory))))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(cl-spec:defproperty window-spilled-group-totals
    ((size (range integer 3 12)) (delta (range integer 1 8)))
  (:about make-window-plan-iterator)
  (:trials (:normal 12))
  (let* ((*backend* nil)
         (*query-temp-directory* (uiop:temporary-directory))
         (*query-work-memory-bytes* 1)
         (source (format nil "~{~a~^ UNION ALL ~}"
                         (loop for i from 1 to size
                               collect (format nil "SELECT ~d AS id,~d AS g,~d AS v"
                                               i (mod i 2) (* i delta)))))
         (all (* delta (/ (* size (1+ size)) 2)))
         (evens (loop for i from 2 to size by 2 sum (* i delta))))
    (loop for whole-p in '(t nil)
          for frame = (if whole-p "ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING"
                          "RANGE UNBOUNDED PRECEDING")
          for sql = (format nil "SELECT d.id,sum(d.v) OVER (ORDER BY d.g ~a) FROM (~a) d ORDER BY d.id"
                            frame source)
          always (equal (subquery-test-rows sql)
                        (loop for i from 1 to size
                              collect (list i (if (or whole-p (oddp i)) all evens)))))))

(cl-spec:defproperty window-group-preserves-ranks-and-aggregates
    ((size (range integer 3 19)) (spill-p boolean) (whole-p boolean))
  (:about make-window-plan-iterator)
  (:trials (:normal 32))
  (let* ((*backend* nil)
         (*query-temp-directory* (uiop:temporary-directory))
         (*query-work-memory-bytes* (if spill-p 1 65536))
         (frame (if whole-p "ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING"
                    "RANGE UNBOUNDED PRECEDING"))
         (sql (format nil "SELECT row_number() OVER w, count(*) OVER w, rank() OVER w, dense_rank() OVER w
                           FROM generate_series(1,~d) AS s(i) WINDOW w AS (ORDER BY (i-1)/2 ~a)
                           ORDER BY 1" size frame)))
    (equal (subquery-test-rows sql)
           (loop for i from 1 to size for group = (floor (1- i) 2)
                 collect (list i (if whole-p size (min size (* 2 (1+ group))))
                               (1+ (* 2 group)) (1+ group))))))

(cl-spec:defproperty window-singleton-promotion
    ((peers (range integer 2 9)) (spill-p boolean))
  (:about make-window-group-iterator)
  (:trials (:normal 24))
  (let ((*backend* nil)
        (*datum-origin-capture* nil)
        (*query-temp-directory* (uiop:temporary-directory)))
    (with-query-temp-files
      (let* ((presence (vector 0))
             (seen 0)
             (limit (+ 2 peers))
             (*query-work-memory-bytes*
               (if spill-p
                   (+ +replay-index-entry-bytes+ (compact-query-row-charge (cons (vector 1 +null+) presence) nil))
                   65536))
             (input (make-sql-iterator
                     (lambda ()
                       (when (< seen limit)
                         (setf (svref presence 0) (incf seen))
                         (values (vector (cond ((= seen 1) 1) ((= seen limit) 3) (t 2)))
                                 t nil nil presence)))))
             (stage '(:order (((:col 1 :type :int4))) :frame (:range :current)
                      :width 2 :sort-required nil :presorted t
                      :functions ((:kind :count :slot 1 :type :int8))))
             (iterator (make-window-plan-iterator input stage)))
        (unwind-protect
             (and (loop for i from 1 to limit
                        always (multiple-value-bind (row present origins toast metadata) (sql-iterator-next iterator)
                                 (declare (ignore origins toast))
                                 (and present (equalp metadata (vector i))
                                      (equalp row (cond ((= i 1) #(1 1))
                                                        ((= i limit) (vector 3 limit))
                                                        (t (vector 2 (1+ peers))))))))
                  (not (nth-value 1 (sql-iterator-next iterator))))
          (close-sql-iterator iterator))))))

(rove:deftest range-peers-use-packed-sort-and-preserve-late-wide-values
    (dolist (wide-p '(nil t))
      (let ((*backend* nil)
            (*datum-origin-capture* nil)
            (*query-temp-directory* (uiop:temporary-directory))
            (*query-work-memory-bytes* 65536)
            (left 512))
        (with-query-temp-files
          (flet ((payload (i) (if (and wide-p (zerop i)) (ash 1 40) i)))
            (let* ((input (make-sql-iterator
                           (lambda ()
                             (when (plusp left)
                               (let ((i (decf left)))
                                 (values (vector (floor i 4) (payload i)) t nil nil #(77)))))))
                   (stage '(:order (((:col 1 :type :int4))) :frame (:range :current)
                            :width 3 :functions ((:kind :count :slot 2 :type :int8))))
                   (iterator (make-window-plan-iterator input stage)))
              (unwind-protect
                   (progn
                     (rove:ok
                      (loop for i below 512
                            for group = (floor i 4)
                            always (multiple-value-bind (row present origins toast presence) (sql-iterator-next iterator)
                                     (declare (ignore origins toast))
                                     (when (and (zerop i) (not wide-p))
                                       (rove:ok (null (query-temp-cleanup-owner-entries *query-temp-cleanup-owner*))))
                                     (and present (equalp presence #(77))
                                          (equalp row (vector group (payload (+ (* 4 group) (- 3 (mod i 4)))) (* 4 (1+ group))))))))
                     (rove:ok (null (nth-value 1 (sql-iterator-next iterator)))))
                (close-sql-iterator iterator))))))))

(cl-spec:defproperty resident-window-mixed-groups
    ((peers (range integer 2 9)) (whole boolean))
  (:about make-window-group-iterator)
  (:trials (:normal 24))
  ;; The middle partition starts with two distinct keys, then has a
  ;; NULL peer group. Its neighbours must stream even after replay.
  (let ((*backend* nil)
        (*datum-origin-capture* nil)
        (*query-temp-directory* (uiop:temporary-directory))
        (*query-work-memory-bytes* (* 4 1024 1024)))
    (with-query-temp-files
      (let* ((size (+ peers 4))
             (left size)
             (payload (copy-seq "abc"))
             (mask (vector 1))
             (stage (list :partition '((:col 1 :type :int4)) :order '(((:col 2 :type :int4)))
                          :frame (if whole '(:range :unbounded-following) '(:range :current))
                          :width 5 :functions '((:kind :rank :slot 3 :type :int8)
                                                (:kind :count :slot 4 :type :int8))))
             (input (make-sql-iterator
                     (lambda ()
                       (when (plusp left)
                         (let* ((i (decf left))
                                (part (cond ((zerop i) 0) ((= i (1- size)) 2) (t 1)))
                                (key (if (and (= part 1) (> i 2)) +null+ i)))
                           (values (vector part key payload) t nil nil mask))))))
             (iterator (make-window-plan-iterator input stage)))
        (unwind-protect
             (and (loop for i below size
                        for part = (cond ((zerop i) 0) ((= i (1- size)) 2) (t 1))
                        for rank = (if (= part 1) (min i 3) 1)
                        for count = (cond ((/= part 1) 1) ((or whole (> i 2)) (+ peers 2)) (t i))
                        always (multiple-value-bind (row present origins toast presence) (sql-iterator-next iterator)
                                 (declare (ignore origins toast))
                                 (and present (equalp presence #(1))
                                      (equalp row (vector part (if (= rank 3) +null+ i) "abc" rank count))
                                      (progn
                                        (setf (char (aref row 2) 0) #\x (aref presence 0) 0)
                                        (and (string= payload "abc") (= (aref mask 0) 1))))))
                  (not (nth-value 1 (sql-iterator-next iterator))))
          (close-sql-iterator iterator))))))

(rove:deftest window-group-transfers-private-output-once
    (unit-check-property 'window-group-preserves-ranks-and-aggregates)
  (unit-check-property 'window-singleton-promotion)
  (unit-check-property 'resident-window-mixed-groups)
  (let* ((*datum-origin-capture* nil)
         (store (make-query-replay-store nil 65536 nil t))
         (scalar (vector 42))
         (text (copy-seq "abc"))
         (presence (vector 7))
         (reader nil))
    (unwind-protect
         (progn
           (append-query-replay-row store scalar nil presence t)
           (append-query-replay-row store (vector text) nil presence)
           (query-row-spool-seal (query-replay-store-spool store))
           (setf (query-replay-store-eof-p store) t
                 reader (make-window-group-reader store)
                 (char text 0) #\z
                 (svref presence 0) 9)
           (rove:ok (query-replay-store-closed-p store))
           (multiple-value-bind (row present origins toast metadata) (sql-iterator-next reader)
             (declare (ignore origins toast))
             (rove:ok (and present (eq scalar row) (equalp metadata #(7)))))
           (let ((row (sql-iterator-next reader)))
             (rove:ok (string= "abc" (svref row 0)))
             (setf (char (svref row 0) 1) #\x)
             (rove:ok (string= "zbc" text)))
           (rove:ok (null (nth-value 1 (sql-iterator-next reader)))))
      (close-sql-iterator reader)
      (close-query-replay-store store))))

(rove:deftest sorted-window-groups-detach-output-across-partition-boundaries
    (let* ((*backend* nil)
           (*datum-origin-capture* nil)
           (*query-work-memory-bytes* 65536)
           (text (copy-seq "abc"))
           (presence (vector 7))
           (keys (list 2 1 1))
           (input (make-sql-iterator
                   (lambda ()
                     (when keys (values (vector (pop keys) text) t nil nil presence)))))
           (stage '(:partition ((:col 1 :type :int4)) :frame (:rows :unbounded-following)
                    :width 3 :functions ((:kind :count :slot 2 :type :int8))))
           (iterator (make-window-plan-iterator input stage)))
      (unwind-protect
           (progn
             (multiple-value-bind (row present origins toast metadata) (sql-iterator-next iterator)
               (declare (ignore origins toast))
               (rove:ok (and present (equalp row #(1 "abc" 2)) (equalp metadata #(7))))
               (setf (char (svref row 1) 0) #\z (svref metadata 0) 9))
             (rove:ok (and (string= text "abc") (equalp presence #(7))))
             (multiple-value-bind (row present origins toast metadata) (sql-iterator-next iterator)
               (declare (ignore origins toast))
               (rove:ok (and present (equalp row #(1 "abc" 2)) (equalp metadata #(7)))))
             (rove:ok (equalp (sql-iterator-next iterator) #(2 "abc" 1)))
             (rove:ok (null (nth-value 1 (sql-iterator-next iterator)))))
        (close-sql-iterator iterator))))

(rove:deftest window-replays-whole-partitions-and-peers
    (unit-check-property 'window-spilled-group-totals))

(cl-spec:defproperty window-native-arguments-respect-filter
    ((size (range integer 2 15)))
  (:about bind-window-aggregate-inputs)
  (:trials (:normal 12))
  (loop for type in '("smallint" "integer" "bigint")
        for sql = (format nil "SELECT sum(mod(abs((-i)::~a), (i-1)::~a)) FILTER (WHERE abs(i)>1) OVER ()::bigint,
                                      count(*) FILTER (WHERE i>1) OVER ()
                               FROM generate_series(1,~d) s(i)" type type size)
        always (equal (subquery-test-rows sql)
                      (make-list size :initial-element (list (- size 2) (1- size))))))

(cl-spec:defproperty terminal-window-repeats-selected-slots
    ((size (range integer 0 25)))
  (:about reduce-terminal-window)
  (:trials (:normal 16))
  (let* ((position 0)
         (input (make-sql-iterator
                 (lambda () (when (< position size) (values (vector (incf position)) t)))))
         (aggregates '((:kind :sum :type :int8 :slot 1 :input (:col 1 :type :int4))
                       (:kind :count :type :int8 :slot 2))))
    (unwind-protect
         (multiple-value-bind (row count) (reduce-terminal-window input aggregates '(1 0 1))
           (and (= count size)
                (equalp row (when (plusp size)
                              (vector size (/ (* size (1+ size)) 2) size)))))
      (close-sql-iterator input))))

(cl-spec:defproperty terminal-window-nullable-endpoints
    ((bits (range integer 0 65535)) (size (range integer 0 16)) (n (range integer 1 18)))
  (:about bind-terminal-window-values)
  (:trials (:normal 64))
  (let* ((data (loop for i below size collect (if (logbitp i bits) i +null+)))
         (eligible (remove +null+ data))
         (pending data)
         (buffer (vector nil))
         (input (make-sql-iterator
                 (lambda () (when pending (setf (svref buffer 0) (pop pending)) (values buffer t)))))
         (column '(:col 1 :type :int4))
         (functions `((:kind :first-value :input (,column) :null-treatment :ignore)
                      (:kind :last-value :input (,column) :null-treatment :ignore)
                      (:kind :nth-value :input (,column (:const ,n)) :null-treatment :ignore)
                      (:kind :nth-value :input (,column (:const ,n)) :null-treatment :respect)
                      (:kind :last-value :input (,column))
                      (:kind :count))))
    (unwind-protect
         (multiple-value-bind (row count)
             (funcall (bind-terminal-window-values functions '(5 1 0 2 3 4 1)) input)
           (let ((tail (or (car (last eligible)) +null+)))
             (and (= count size)
                  (equalp row (when (plusp size)
                                (vector size tail (or (first eligible) +null+)
                                        (or (nth (1- n) eligible) +null+)
                                        (or (nth (1- n) data) +null+)
                                        (car (last data)) tail))))))
      (close-sql-iterator input))))

(cl-spec:defproperty ordered-window-prefix-preserves-rows
    ((size (range integer 4 41)) (pivot (range integer 1 40)))
  (:about collect-ordered-window-rows)
  (:trials (:normal 24))
  (loop for failure in '(nil :inversion :noninteger :budget)
        always
        (let* ((*datum-origin-capture* nil)
               (stop (1+ (mod pivot (1- size))))
               (rows (loop for i below size
                           for key = (cond ((and (= i stop) (eq failure :inversion)) -1)
                                           ((and (= i stop) (eq failure :noninteger)) "late")
                                           (t (floor i 2)))
                           collect (cons (cons (vector key) (vector i)) (vector (+ i 100)))))
               (remaining rows)
               (seen nil)
               (input (make-sql-iterator
                       (lambda ()
                         (when remaining
                           (let ((entry (pop remaining)))
                             (values (car entry) t nil nil (cdr entry))))))))
          (flet ((consume (row) (push (cons row *query-row-presence*) seen)))
            (unwind-protect
                 (multiple-value-bind (entries complete)
                     (collect-ordered-window-rows input '(((:sort-output 1))) (if (eq failure :budget) 4096 65536) #'consume)
                   (unless complete (map-sql-iterator input #'consume))
                   (and (eq complete (null failure))
                        (null remaining)
                        (if complete (and (null seen) (equal rows entries))
                            (and (null entries) (equal rows (nreverse seen))))))
              (close-sql-iterator input))))))

(cl-spec:defproperty terminal-relative-window-slots
    ((distance (range integer 1 5)) (size (range integer 6 22)))
  (:about make-buffered-window-stage)
  (:trials (:normal 16))
  (let* ((*backend* nil)
         (*datum-origin-capture* nil)
         (*query-plan-instrumentation-p* nil)
         (*query-sort-project* nil)
         (*query-work-memory-bytes* 65536)
         (index 0)
         (input (make-sql-iterator
                 (lambda () (when (< index size) (values (vector (incf index)) t)))))
         (stage (list :private-input-p t :width 3 :order '(((:col 1 :type :int4)))
                      :frame '(:range :current)
                      :functions
                      `((:kind :lead :slot 1 :type :int4
                         :input ((:col 1 :type :int4) (:const ,distance :type :int4)))
                        (:kind :lag :slot 2 :type :int4
                         :input ((:col 1 :type :int4) (:const 1 :type :int4))))))
         (node (list :project '((:expr (:col 3)) (:expr (:col 2)) (:expr (:col 3))) (list :window stage))))
    (multiple-value-bind (slots mode) (terminal-window-result-indices node)
      (let ((reader (make-buffered-window-stage input stage nil (lambda (results row) (values (cons row results) t)))))
        (unwind-protect
             (and (eq mode :relative) (equal slots '(1 0 1))
                  (loop for i from 1 to size
                        for pair = (sql-iterator-next reader)
                        for row = (cdr pair)
                        always (and (eql i (aref (car pair) 0))
                                    (eql (if (= i 1) +null+ (1- i)) (aref row 1))
                                    (eql (if (> (+ i distance) size) +null+ (+ i distance)) (aref row 0))))
                  (not (nth-value 1 (sql-iterator-next reader))))
          (close-sql-iterator reader))))))

(cl-spec:defproperty terminal-peer-aggregate-counts
    ((peers (range integer 2 32)) (partitions (range integer 1 4)))
  (:about make-window-group-iterator)
  (:trials (:normal 24))
  (let* ((*backend* nil)
         (*datum-origin-capture* nil)
         (*query-plan-instrumentation-p* nil)
         (*query-sort-project* nil)
         (*query-work-memory-bytes* 65536)
         (functions '((:kind :count :slot 2 :type :int8)))
         (stage (list :partition '((:col 1 :type :int4)) :order '(((:col 2 :type :int4)))
                      :frame '(:range :current) :width 3 :functions functions))
         (node (list :project '((:expr (:col 3)) (:expr (:col 3))) (list :window stage)))
         (size (* partitions (1+ peers)))
         (left size)
         (input (make-sql-iterator
                 (lambda ()
                   (when (plusp left)
                     (multiple-value-bind (part i) (floor (decf left) (1+ peers))
                       (values (vector part (if (zerop i) +null+ 1)) t))))))
         (reader (make-window-group-iterator input stage functions functions nil
                                             (lambda (results row)
                                               (declare (ignore row))
                                               (values (aref results 0) t)))))
    (unwind-protect
         (multiple-value-bind (indices mode) (terminal-window-result-indices node)
           (and (eq mode :peer-aggregate) (equal indices '(0 0))
                (not (terminal-window-result-indices node t))
                (loop for i below size
                      always (eql (sql-iterator-next reader)
                                  (if (= (mod i (1+ peers)) peers) (1+ peers) peers)))
                (not (nth-value 1 (sql-iterator-next reader)))))
      (close-sql-iterator reader))))

(rove:deftest terminal-peer-aggregate-counts-check
    (unit-check-property 'terminal-peer-aggregate-counts))

(rove:deftest terminal-relative-window-slots-check
    (unit-check-property 'ordered-window-prefix-preserves-rows)
  (unit-check-property 'terminal-relative-window-slots)
  (let* ((*backend* nil)
         (*datum-origin-capture* nil)
         (*query-plan-instrumentation-p* nil)
         (*query-sort-project* nil)
         (*query-work-memory-bytes* 65536)
         (stage '(:private-input-p t :width 3 :order (((:col 1 :type :int4)))
                  :frame (:range :current)
                  :functions ((:kind :lead :slot 1 :type :int4
                               :input ((:col 1 :type :int4) (:const 0 :type :int4)))
                              (:kind :lag :slot 2 :type :int4
                               :input ((:col 1 :type :int4) (:const 1 :type :int4) (:const 42 :type :int4))))))
         (node (list :project '((:expr (:col 3)) (:expr (:col 2)) (:expr (:col 3)))
                     (list :window stage '(:window-input ((:const 7 :type :int4)) (:result) 3))))
         (reader (make-terminal-window-iterator node nil t))
         (sorted (make-sorted-window-input node nil '(((:col 1)) ((:sort-output 2))))))
    (unwind-protect
         (progn
           (let ((pair (sql-iterator-next sorted)))
             (rove:ok (equalp (car pair) #(42 7 42)))
             (rove:ok (eql (aref (cdr pair) 0) 7)))
           (rove:ok (null (make-sorted-window-input node nil '(((:col 2))))))
           (rove:ok (null (make-sorted-window-input node nil '(((:const 3))))))
           (rove:ok (null (make-sorted-window-input (list :project '((:expr (:col 1))) (third node)) nil '(((:col 1))))))
           (rove:ok (equalp (sql-iterator-next reader) #(42 7 42)))
           (rove:ok (not (nth-value 1 (sql-iterator-next reader)))))
      (close-sql-iterator sorted)
      (close-sql-iterator reader))))

(cl-spec:defproperty window-run-rejects-variable-null-suffix
    ((width (range integer 1 12)) (value (range integer -500 500)))
  (:about make-integer-window-run)
  (:trials (:normal 40))
  (flet ((item (last)
           (let ((row (make-array width :initial-element value)))
             (setf (aref row (1- width)) last)
             (make-query-sort-item-with-metadata 0 nil (cons #(1) row) nil nil))))
    (let ((full (item value)) (short (item +null+)) (order '(((:sort-output 1)))))
      (and (make-integer-window-run short order 8192 (list short))
           (null (make-integer-window-run full order 8192 (list short)))
           (null (make-integer-window-run short order 8192 (list full)))))))

(cl-spec:defproperty sorted-range-prefix-targets
    ((width (range integer 1 32)) (count (range integer 1 9)))
  (:about terminal-window-result-indices)
  (:trials (:normal 40))
  (let* ((*datum-origin-capture* nil)
         (*query-plan-instrumentation-p* nil)
         (*query-sort-project* nil)
         (functions (loop for kind in '(:rank :lag :sum :dense-rank)
                          for slot from width collect (list :kind kind :slot slot)))
         (stage (list :functions functions :order '(((:col 1))) :frame '(:range :current)))
         (indices (loop for i below count collect (mod (- 3 i) 4)))
         (targets (loop for index in indices collect (list :expr (list :col (+ width index 1)))))
         (node (list :project targets (list :window stage))))
    (multiple-value-bind (actual mode slots) (terminal-window-result-indices node t)
      (and (eq mode :range-prefix) (= slots width) (equal indices actual)
           (null (terminal-window-result-indices node))
           (loop for frame in '((:range :current :current) (:rows :current) (:range :unbounded-following))
                 do (setf (getf stage :frame) frame)
                 always (null (terminal-window-result-indices node t)))))))

(cl-spec:defproperty compact-window-peer-boundaries
    ((size (range integer 4 120)) (duplicate boolean) (descending boolean))
  (:about compact-window-singletons-p)
  (:trials (:normal 48))
  ;; The first key repeats. Only the full key can distinguish all rows.
  ;; A duplicate at the far end of the input must meet its peer after sorting.
  (let* ((a (make-array size :element-type '(signed-byte 32)))
         (b (make-array size :element-type '(signed-byte 32)))
         (run (make-compact-sort-run :leading a :trailing b :count size))
         (order (list (cons '(:sort-output 1) descending)
                      (cons '(:sort-output 2) (not descending)))))
    (dotimes (i size)
      (let ((value (if (and duplicate (= i (1- size))) 0 i)))
        (setf (aref a i) (- (mod value 3) 1)
              (aref b i) (- value))))
    (let ((index (make-compact-sort-index run (compact-sort-run-permutation run order))))
      (and (not (compact-window-singletons-p index 0))
           (not (compact-window-singletons-p index 1))
           (eq (not duplicate) (compact-window-singletons-p index 2))
           (eq (not duplicate) (compact-window-singletons-p index nil))))))

(cl-spec:defproperty compact-window-partitions-match-linear-scan
    ((size (range integer 1 201))
     (step (range integer 1 25))
     (descending boolean)
     (two-keys boolean))
  (:about compact-window-prefix-end)
  (:trials (:normal 64))
  (let* ((a (make-array size :element-type '(signed-byte 32)))
         (b (make-array size :element-type '(signed-byte 32)))
         (run (make-compact-sort-run :leading a :trailing b :count size))
         (order (list (cons '(:sort-output 1) descending)
                      (cons '(:sort-output 2) (not descending)))))
    (dotimes (i size)
      (setf (aref a i) (- (mod i 5) 3)
            (aref b i) (floor i step)))
    (let* ((indices (compact-sort-run-permutation run order))
           (index (make-compact-sort-index run indices))
           (prefix (if two-keys 2 1)))
      (flet ((key (slot)
               (let ((row (aref indices slot)))
                 (if two-keys (vector (aref a row) (aref b row)) (vector (aref a row))))))
        (loop for start = 0 then expected
              while (< start size)
              for first = (key start)
              for expected = (loop for i from (1+ start) below size
                                   unless (equalp first (key i)) return i
                                     finally (return size))
              always (and (equalp (list expected first (= expected size))
                                  (multiple-value-list (window-sort-partition-bounds index start prefix)))
                          (equal (list expected nil (= expected size))
                                 (multiple-value-list (window-sort-partition-bounds index start prefix nil)))))))))

(rove:deftest compact-window-partition-key-and-slide
    (unit-check-property 'compact-window-partitions-match-linear-scan))

(rove:deftest packed-window-range-ranks-reset-across-partitions
    (dolist (duplicate '(nil t))
      (let ((*backend* nil)
            (*datum-origin-capture* nil)
            (*query-temp-directory* (uiop:temporary-directory))
            (*query-work-memory-bytes* 65536)
            (left 512))
        (with-query-temp-files
          (let* ((stage '(:partition ((:col 1 :type :int4)) :order (((:col 2 :type :int4)))
                          :frame (:range :current) :width 5
                          :functions ((:kind :rank :slot 2 :type :int8)
                                      (:kind :dense-rank :slot 3 :type :int8)
                                      (:kind :count :slot 4 :type :int8))))
                 (input (make-sql-iterator
                         (lambda ()
                           (when (plusp left)
                             (let ((i (decf left)))
                               ;; One late tie in the first partition leaves the second unique.
                               (values (vector (mod i 2) (if (and duplicate (= i 2)) 0 (floor i 2))) t))))))
                 (iterator (make-window-plan-iterator input stage)))
            (unwind-protect
                 (progn
                   (rove:ok
                    (loop for i below 512
                          for position = (1+ (mod i 256))
                          for expected = (cond ((and duplicate (< i 2)) #(0 0 1 1 2))
                                               ((and duplicate (< i 256)) (vector 0 i position i position))
                                               (t (vector (floor i 256) (1- position) position position position)))
                          always (equalp expected (sql-iterator-next iterator))))
                   (rove:ok (not (nth-value 1 (sql-iterator-next iterator)))))
              (close-sql-iterator iterator)))))))

(rove:deftest packed-window-whole-partition-counts
    (dolist (duplicate '(nil t))
      (let ((*backend* nil)
            (*datum-origin-capture* nil)
            (*query-temp-directory* (uiop:temporary-directory))
            (*query-work-memory-bytes* 65536)
            (left 512))
        (with-query-temp-files
          (let* ((stage '(:partition ((:col 1 :type :int4)) :frame (:rows :unbounded-following)
                          :width 2 :functions ((:kind :count :slot 1 :type :int8))))
                 (input (make-sql-iterator
                         (lambda ()
                           (when (plusp left)
                             (let ((key (decf left)))
                               (values (vector (if (and duplicate (= key 511)) 0 key)) t))))))
                 (iterator (make-window-plan-iterator input stage)))
            (unwind-protect
                 (progn
                   (rove:ok (loop for i below 512
                                  for key = (if duplicate (max 0 (1- i)) i)
                                  for count = (if (and duplicate (zerop key)) 2 1)
                                  always (equalp (sql-iterator-next iterator) (vector key count))))
                   (rove:ok (not (nth-value 1 (sql-iterator-next iterator)))))
              (close-sql-iterator iterator)))))))

(rove:deftest compact-window-peer-boundaries-check
    (unit-check-property 'compact-window-peer-boundaries))

(rove:deftest sorted-range-prefix-targets-check
    (unit-check-property 'sorted-range-prefix-targets))

(rove:deftest sorted-range-source-targets
    (unit-check-property 'window-run-rejects-variable-null-suffix)
  (let* ((*datum-origin-capture* nil) (*query-plan-instrumentation-p* nil) (*query-sort-project* nil)
                                      (column '(:col 1 :type :int4))
                                      (slot (list :col 2 :type :int4 :window-input-expression column))
                                      (fn (list :kind :sum :input slot :slot 2 :aggregate-filter (list :binop ">" slot '(:const 0))))
                                      (stage (list :private-input-p t :functions (list fn) :order (list (list slot))
                                                   :frame '(:range-offset :current (:following (:const 1 :type :int4)))))
                                      (scan '(:seq-scan 0 42))
                                      (input (list :window-input (list column) scan 3))
                                      (node (list :project (list (list :expr slot) '(:expr (:col 3)) (list :expr slot))
                                                  (list :window stage input)))
                                      (order '(((:sort-output 1)))))
    (rove:ok (null (terminal-window-result-indices node)))
    (rove:ok (equal '(-1 0 -1) (terminal-window-result-indices node t)))
    (multiple-value-bind (source restored) (terminal-window-input input stage order)
      (let ((aggregate (first (getf restored :functions))))
        (rove:ok (eq source scan))
        (rove:ok (equal column (getf aggregate :input)))
        (rove:ok (equal column (third (getf aggregate :aggregate-filter))))))
    (rove:ok (null (make-sorted-window-input node nil '(((:col 1))))))
    (setf (getf (cddr slot) :type) :text)
    (rove:ok (null (terminal-window-result-indices node t)))
    (setf (getf (cddr slot) :type) :int4
          (getf (cddr slot) :window-input-expression) (list :binop "+" column column))
    (rove:ok (null (terminal-window-result-indices node t)))
    (rove:ok (eq input (terminal-window-input input stage order)))))

(cl-spec:defproperty scalar-range-partition-readers
    ((size (range integer 8 34)))
  (:about make-window-stage-source)
  (:trials (:normal 12))
  (loop for inverted in '(nil t)
        always
        (let* ((*backend* nil)
               (*datum-origin-capture* nil)
               (*query-work-memory-bytes* 4194304)
               (ordinal 0)
               (input (make-sql-iterator
                       (lambda ()
                         (when (< ordinal size)
                           (let ((i (if inverted (- size 1 ordinal) ordinal)))
                             (incf ordinal)
                             (values (vector i (if (zerop i) +null+ i)) t nil nil (vector i)))))))
               (stage '(:private-input-p t :order (((:col 2 :type :int8) . :asc-nulls-first))))
               (cursor (cons nil 0))
               (source (make-window-stage-source input stage nil cursor nil t))
               (next (make-window-partition-store-reader source 0 :sorted-index cursor)))
          (unwind-protect
               (let ((store (funcall next)))
                 (unwind-protect
                      (let* ((a (make-window-partition-reader store))
                             (b (make-window-partition-reader store :mode :lookup))
                             (first (sql-iterator-next a)))
                        (and (= ordinal size)
                             (or inverted (eq +null+ (caar (svref (query-replay-store-memory-rows store) 0))))
                             (loop for i below size
                                   always (multiple-value-bind (item present origins toast presence)
                                              (sql-iterator-next b)
                                            (declare (ignore origins toast))
                                            (and present (equalp presence (vector i))
                                                 (equalp (car item) (vector (if (zerop i) +null+ i)))
                                                 (= (svref (cdr item) 0) i))))
                             (eq +null+ (svref (car first) 0))
                             (equalp #(1) (car (sql-iterator-next a)))))
                   (close-query-replay-store store)))
            (close-sql-iterator source)))))

(cl-spec:defproperty independent-range-boundary-positions
    ((groups (range integer 3 12)) (peers (range integer 1 5)))
  (:about make-window-range-bound-seeker)
  (:trials (:normal 12))
  (let ((*query-temp-directory* (uiop:temporary-directory))
        (*datum-origin-capture* nil))
    (with-query-temp-files ()
                           (loop for mode in '(:resident :spill :indexed)
                                 always
                                 (let* ((store (make-query-replay-store nil (if (eq mode :resident) 65536 1)
                                                                        nil t (eq mode :indexed))))
                                   (unwind-protect
                                        (progn
                                          (dotimes (i (* groups peers))
                                            (append-query-replay-row store (cons (vector (floor i peers)) (vector i)) nil nil))
                                          (seal-query-replay-store store)
                                          (let ((head (make-window-range-bound-seeker store nil 0 nil t))
                                                (tail (make-window-range-bound-seeker store nil 0 nil nil)))
                                            (multiple-value-bind (reader restore) (make-window-partition-reader store :bookmark-p t)
                                              (let ((first (funcall restore))
                                                    (start (funcall head 0))
                                                    (end (funcall tail 0)))
                                                (and (eq (eq mode :resident)
                                                         (null (query-row-spool-pathname (query-replay-store-spool store))))
                                                     (not (eq start end))
                                                     (loop for group below groups
                                                           always (and (eq start (funcall head group))
                                                                       (eq end (funcall tail group))
                                                                       (= (car start) (* group peers))
                                                                       (= (car end) (* (1+ group) peers))
                                                                       (progn (funcall restore start)
                                                                              (= (svref (cdr (sql-iterator-next reader)) 0)
                                                                                 (* group peers)))))
                                                     (not (eq first (funcall restore)))
                                                     (progn (funcall restore first)
                                                            (equalp #(0) (cdr (sql-iterator-next reader)))))))))
                                     (close-query-replay-store store)))))))

(rove:deftest range-boundary-position-lifetime
    (unit-check-property 'independent-range-boundary-positions))

(rove:deftest scalar-range-ordered-and-fallback
    (unit-check-property 'scalar-range-partition-readers))

(rove:deftest terminal-range-restores-column-slots
    (let* ((column '(:col 1 :type :int4))
           (slot (list :col 2 :type :int4 :window-input-expression column))
           (order (list (list slot :desc)))
           (descriptor (list :kind :sum :input (list :binop "+" slot column)
                             :aggregate-filter (list :binop ">" slot '(:const 0))
                             :order order))
           (stage (list :private-input-p t :order order :functions (list descriptor)))
           (scan '(:seq-scan 0 42))
           (input (list :window-input (list column) scan 3))
           (saved (copy-tree stage)))
      (multiple-value-bind (source restored) (terminal-window-input input stage)
        (let ((function (first (getf restored :functions))))
          (rove:ok (eq scan source))
          (rove:ok (equal (getf restored :order) '(((:col 1 :type :int4) :desc))))
          (rove:ok (equal (third (getf function :input)) column))
          (rove:ok (equal (third (getf function :aggregate-filter)) column))
          (rove:ok (equal stage saved))))
      (setf (second input) (list (list :binop "+" column column)))
      (multiple-value-bind (source unchanged) (terminal-window-input input stage)
        (rove:ok (eq source input))
        (rove:ok (eq stage unchanged)))))

(rove:deftest relative-sort-reuses-only-single-evaluation-keys
    (let* ((column '(:col 1 :type :int4))
           (key (list :binop "/" column '(:const 3)))
           (slot (list :col 2 :window-input-expression column))
           (computed (list :col 3 :window-input-expression key))
           (order (list (cons slot t) '((:sort-output 1))))
           (scan '(:seq-scan 0 42))
           (input (list :window-input (list column key) scan 4))
           (fn (list :kind :lead :input (list slot)))
           (stage (list :private-input-p t :partition (list computed)
                        :order (list (list slot)) :functions (list fn)))
           (saved (copy-tree (list input stage order))))
      (multiple-value-bind (source restored keys) (terminal-window-input input stage order)
        (rove:ok (eq source scan))
        (rove:ok (equal (getf restored :partition) (list key)))
        (rove:ok (equal (getf (first (getf restored :functions)) :input) (list column)))
        (rove:ok (equal keys (list (cons column t) '((:sort-output 1)))))
        (rove:ok (equal saved (list input stage order))))
      (rove:ok (eq input (terminal-window-input input stage (list (list computed)))))
      (setf (getf fn :input) (list slot (list :binop "+" computed column)))
      (rove:ok (eq input (terminal-window-input input stage order)))
      (setf (getf fn :input) (list slot)
            (getf stage :order) (list (list computed)))
      (rove:ok (eq input (terminal-window-input input stage order)))))

(rove:deftest terminal-range-offset-requires-only-aggregate-targets
    (let* ((*datum-origin-capture* nil)
           (*query-plan-instrumentation-p* nil)
           (*query-sort-project* nil)
           (stage (list :functions '((:kind :sum :slot 2) (:kind :min :slot 3))
                        :partition '((:col 1 :type :int4))
                        :order '(((:col 2 :type :int4) . :asc))
                        :frame '(:range-offset :current (:preceding (:const 1 :type :int4)))))
           (node (list :project '((:expr (:col 4)) (:expr (:col 3)) (:expr (:col 4)))
                       (list :window stage))))
      (rove:ok (equal '(1 0 1) (terminal-window-result-indices node)))
      (let ((*query-plan-instrumentation-p* t))
        (rove:ok (null (terminal-window-result-indices node))))
      (let ((*datum-origin-capture* t))
        (rove:ok (null (terminal-window-result-indices node))))
      (setf (second node) '((:expr (:col 1))))
      (rove:ok (null (terminal-window-result-indices node)))
      (setf (second node) '((:expr (:col 3)))
            (getf stage :functions) '((:kind :sum :slot 2) (:kind :rank :slot 3)))
      (rove:ok (null (terminal-window-result-indices node)))))

(rove:deftest terminal-whole-frame-window-admission
    (unit-check-property 'terminal-window-nullable-endpoints)
  (let ((head '(:kind :first-value :input ((:col 1 :type :int4)))))
    (rove:ok (null (bind-terminal-window-values (list head) '(0))))
    (dolist (other '((:kind :count :aggregate-filter (:const t))
                     (:kind :sum :input (:col 1 :type :int4))
                     (:kind :last-value :input ((:col 1 :type :text)))
                     (:kind :last-value :input ((:call volatile-function)))
                     (:kind :nth-value :input ((:col 1 :type :int4) (:const 0)))
                     (:kind :nth-value :input ((:col 1 :type :int4) (:col 2 :type :int4)))))
      (rove:ok (null (bind-terminal-window-values (list head other '(:kind :count)) '(0 1 2)))))
    (rove:ok (null (bind-terminal-window-endpoint head (vector nil) 0 8))))
  (unit-check-property 'terminal-window-repeats-selected-slots)
  (let* ((*datum-origin-capture* nil)
         (*query-plan-instrumentation-p* nil)
         (stage (list :functions '((:kind :count :slot 2)) :frame '(:range :current)))
         (node (list :project '((:expr (:col 3 :type :int8))) (list :window stage))))
    (rove:ok (equal '(0) (terminal-window-result-indices node)))
    (let ((*datum-origin-capture* t))
      (rove:ok (null (terminal-window-result-indices node))))
    (setf (getf stage :frame) '(:rows :current))
    (rove:ok (null (terminal-window-result-indices node)))
    (setf (getf stage :frame) '(:rows :unbounded-following)
          (second node) '((:expr (:col 1 :type :int4))))
    (rove:ok (null (terminal-window-result-indices node)))))

(rove:deftest window-native-strict-argument-order
    (unit-check-property 'window-native-arguments-respect-filter)
  (let* ((query (first (parse-statements "SELECT sum(mod(abs(i),2)) OVER () FROM generate_series(1,2) s(i)")))
         (input (getf (first (getf (prepare-select query) :windows)) :input)))
    (rove:ok (simple-scalar-expression-p input t :native-integer-calls))
    (rove:ok (= 1 (funcall (bind-simple-scalar-expression input :row) #(-3)))))
  ;; NULL in the first position must not hide an error in the second.
  (rove:ok (signals-sqlstate-p "22012" (subquery-test-rows
                                        "SELECT sum(mod(NULL::integer, 1/(i-1))) OVER () FROM generate_series(1,2) s(i)"))))

(cl-spec:defproperty window-conditional-readers-match-interpreter
    ((value (range integer -8 8)))
  (:about bind-integer-aggregate-expression)
  (:trials (:normal 24))
  (let* ((query (first (parse-statements
                        "SELECT sum(CASE abs(i) WHEN 0 THEN 9 WHEN 1 THEN CASE i WHEN -1 THEN 3 ELSE 4 END
                                         ELSE coalesce(i, 7, 1/(i-i)) END) OVER (),
                                max(greatest(i, least(i, -i), NULL::int)) OVER (),
                                sum(CASE WHEN i = 0 THEN 0 ELSE 12/i END) OVER ()
                         FROM generate_series(1,2) s(i)")))
         (windows (getf (prepare-select query) :windows)))
    (and (= 3 (length windows))
         (loop for descriptor in windows
               for input = (getf descriptor :input)
               for reader = (bind-integer-aggregate-expression input t)
               always (and reader
                           (loop for i in (list +null+ -1 0 1 value)
                                 for row = (vector i)
                                 always (eql (eval-expr input row) (funcall reader row))))))))

(rove:deftest window-conditionals-preserve-null-and-branch-order
    (unit-check-property 'window-conditional-readers-match-interpreter)
  (rove:ok (signals-sqlstate-p "22012" (subquery-test-rows
                                        "SELECT max(greatest(i, 1/(i-1))) OVER () FROM generate_series(1,2) s(i)"))))

(rove:deftest window-aggregate-groups-reset-at-frame-boundaries
    (let ((*backend* nil)
          (*query-temp-directory* (uiop:temporary-directory)))
      (dolist (*query-work-memory-bytes* '(1 65536))
        (rove:ok
         (equal (subquery-test-rows
                 "SELECT i,
                         sum(i) OVER (PARTITION BY (i-1)/4 ORDER BY (i-1)/2 RANGE CURRENT ROW),
                         sum(i) OVER (PARTITION BY (i-1)/4 ORDER BY (i-1)/2 RANGE UNBOUNDED PRECEDING),
                         sum(i) OVER (PARTITION BY (i-1)/4 ORDER BY (i-1)/2
                                      ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING)
                  FROM generate_series(1,8) s(i) ORDER BY i")
                '((1 3 3 10) (2 3 3 10) (3 7 10 10) (4 7 10 10)
                  (5 11 11 26) (6 11 11 26) (7 15 26 26) (8 15 26 26)))))))

(cl-spec:defproperty window-generated-prefix-totals
    ((size (range integer 1 12)) (delta (range integer -10 10)) (range-p boolean))
  (:about make-window-plan-iterator)
  (:trials (:normal 150))
  (let* ((source (format nil "~{~a~^ UNION ALL ~}"
                         (loop for index from 1 to size
                               collect (format nil "SELECT ~d AS id,~d AS v" index (* delta index)))))
         (sql (format nil "SELECT d.id,sum(d.v) OVER (ORDER BY d.id ~a UNBOUNDED PRECEDING),row_number() OVER(ORDER BY d.id) FROM (~a) d ORDER BY d.id"
                      (if range-p "RANGE" "ROWS") source))
         (expected (loop for index from 1 to size
                         collect (list index (* delta (/ (* index (1+ index)) 2)) index))))
    (equal (subquery-test-rows sql) expected)))

(rove:deftest window-generated-prefix-totals-check
    (unit-check-property 'window-generated-prefix-totals))

(cl-spec:defproperty stacked-window-order-prefix
    ((size (range integer 2 24)) (descending boolean) (reverse-p boolean))
  (:about window-plan-stages window-stage-satisfies-order-p)
  (:trials (:normal 48))
  (let* ((direction (if descending "DESC" "ASC"))
         (second-desc (if reverse-p (not descending) descending))
         (sql (format nil "SELECT i, row_number() OVER (ORDER BY i ~a, i%2),
                              sum(i) OVER (ORDER BY i ~a)
                            FROM generate_series(1,~d) s(i) ORDER BY i"
                      direction (if second-desc "DESC" "ASC") size))
         (ast (first (parse-statements sql)))
         (stages (window-plan-stages (prepare-select ast))))
    (and (= 2 (length stages))
         (eq (not reverse-p) (getf (second stages) :presorted))
         (equal (subquery-test-rows sql)
                (loop for i from 1 to size
                      collect (list i (if descending (- (1+ size) i) i)
                                    (if second-desc
                                        (loop for j from i to size sum j)
                                        (loop for j from 1 to i sum j))))))))

(cl-spec:defproperty window-incremental-prefix-groups
    ((size (range integer 1 32)) (width (range integer 1 8)) (descending boolean) (stop-early boolean))
  (:about make-window-incremental-sort)
  (:trials (:normal 64))
  (let* ((position 0)
         (closed nil)
         (input (make-sql-iterator
                 (lambda ()
                   (when (< position size)
                     (let ((i position))
                       (incf position)
                       (values (cons (vector (if (< i width) +null+ (floor i width)) i)
                                     (vector i)) t))))
                 (lambda () (setf closed t))))
         (reader (make-window-incremental-sort
                  input (list (list '(:sort-output 1)) (cons '(:sort-output 2) descending)) 1))
         (expected (loop for start from 0 below size by width
                         for group = (loop for i from start below (min size (+ start width)) collect i)
                         append (if descending (reverse group) group))))
    (and (unwind-protect
              (let ((first (sql-iterator-next reader)))
                (and (= position (min size (1+ width)))
                     (if stop-early
                         (= (first expected) (aref (cdr first) 0))
                         (equal expected
                                (cons (aref (cdr first) 0)
                                      (loop for row = (sql-iterator-next reader)
                                            while row collect (aref (cdr row) 0)))))))
           (close-sql-iterator reader))
         closed)))

(rove:deftest window-ordered-limit-rows-check
    (unit-check-property 'window-ordered-limit-rows)
  (unit-check-property 'stacked-window-order-prefix)
  (unit-check-property 'window-incremental-prefix-groups))

(rove:deftest incremental-window-sort-needs-direct-limit-demand
    (let ((*backend* nil))
      (flet ((prefix (suffix &optional (modifier ""))
               (let* ((sql (format nil "SELECT ~a i, sum(i) OVER (PARTITION BY i%2 ORDER BY i DESC),
                                         count(*) OVER (PARTITION BY i%2 ORDER BY i)
                                       FROM generate_series(1,8) s(i) ~a" modifier suffix))
                      (stages (window-plan-stages (prepare-select (first (parse-statements sql))))))
                 (getf (second stages) :presorted-prefix))))
        (rove:ok (eql 1 (prefix "LIMIT 1")))
        (rove:ok (eql 1 (prefix "ORDER BY i%2, i LIMIT 4")))
        (rove:ok (null (prefix "LIMIT 1 OFFSET 2")))
        (rove:ok (null (prefix "ORDER BY i LIMIT 1")))
        (rove:ok (null (prefix "ORDER BY i%2, i FETCH FIRST 1 ROW WITH TIES")))
        (rove:ok (null (prefix "LIMIT 1" "DISTINCT")))
        (rove:ok (null (prefix ""))))))

(rove:deftest final-window-order-must-cover-the-requested-prefix
    (let ((*backend* nil))
      (flet ((root (targets order)
               (let ((sql (format nil "SELECT ~a FROM generate_series(1,8) s(i) ORDER BY ~a"
                                  targets order)))
                 (query-plan-physical (plan-select-query (first (parse-statements sql)))))))
        (let ((partitioned "i, rank() OVER(PARTITION BY i%2 ORDER BY i DESC)")
              (ranked "i AS k, rank() OVER(ORDER BY i DESC NULLS LAST)"))
          (rove:ok (eq :project (first (root partitioned "i%2"))))
          (rove:ok (eq :project (first (root partitioned "i%2, i DESC"))))
          (rove:ok (eq :sort (first (root partitioned "i DESC"))))
          (rove:ok (eq :sort (first (root partitioned "i%2, i"))))
          (rove:ok (eq :project (first (root ranked "k DESC NULLS LAST"))))
          (rove:ok (eq :sort (first (root ranked "k DESC NULLS FIRST"))))
          (rove:ok (eq :sort (first (root ranked "k DESC NULLS LAST, 2"))))
          (rove:ok (eq :sort (first (root "rank() OVER(ORDER BY i), rank() OVER(ORDER BY i DESC)" "i"))))
          (let ((limited (root ranked "1 DESC NULLS LAST LIMIT 3 OFFSET 2")))
            (rove:ok (eq :limit (first limited)))
            (rove:ok (eq :project (first (third limited)))))))))

(rove:deftest window-order-keeps-null-keys-and-peers
    (let ((*backend* nil)
          (*query-temp-directory* (uiop:temporary-directory)))
      (dolist (*query-work-memory-bytes* '(1 65536))
        (rove:ok (equal (subquery-test-rows
                         "SELECT i%3, rank() OVER(ORDER BY nullif(i%3,1) DESC NULLS LAST)
                          FROM generate_series(1,6) s(i)
                          ORDER BY nullif(i%3,1) DESC NULLS LAST")
                        '((2 1) (2 1) (0 3) (0 3) (1 5) (1 5)))))))

(cl-spec:defproperty window-ordered-limit-rows
    ((size (range integer 1 16)) (skip (range integer 0 16)) (descending boolean))
  (:about window-satisfies-order-p)
  (:trials (:normal 80))
  (let* ((direction (if descending "DESC" "ASC"))
         (sql (format nil "SELECT i, row_number() OVER (ORDER BY i ~a)
                           FROM generate_series(1,~d) s(i)
                           ORDER BY 1 ~a LIMIT 3 OFFSET ~d" direction size direction skip))
         (expected (loop for index from skip below (min size (+ skip 3))
                         collect (list (if descending (- size index) (1+ index)) (1+ index)))))
    (equal expected (subquery-test-rows sql))))

(rove:deftest window-key-sharing-and-probe-cleanup
    (let* ((prepared (prepare-select (first (parse-statements
                                             "SELECT sum(nextval('unused'::text)::int4),rank() OVER(ORDER BY sum(nextval('unused'::text)::int4))")))))
      (rove:ok (= 1 (getf prepared :aggregate-count))))
  (let* ((prepared (prepare-select (first (parse-statements
                                           "SELECT DISTINCT sum(nextval('unused'::text)) OVER(ORDER BY 1) ORDER BY sum(nextval('unused'::text)) OVER(ORDER BY 1)")))))
    (rove:ok (= 1 (length (getf prepared :windows)))))
  (let ((plan (plan-select-query (first (parse-statements "SELECT rank() OVER(ORDER BY 1)")))))
    (rove:ok (search "WindowAgg" (format-query-plan plan)))))

(rove:deftest window-unsupported-features-are-explicit
    (dolist (sql '("SELECT sum(DISTINCT 1) OVER()" "SELECT rank() FILTER(WHERE true) OVER()"
                   "SELECT sum(1) OVER(ROWS 1 PRECEDING)"
                   "SELECT rank() OVER(GROUPS UNBOUNDED PRECEDING)"
                   "SELECT rank() OVER(ROWS UNBOUNDED PRECEDING EXCLUDE CURRENT ROW)"))
      (rove:ok (signals-sqlstate-p "0A000" (prepare-select (first (parse-statements sql)))) sql)))
