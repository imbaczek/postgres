;;;; join-tests.lisp -- migrated unit regressions; run with pg-unit-tests.
(in-package #:pg)

(cl-spec:defproperty join-estimate-preserves-outer-sides
    ((left (range integer 1 5000)) (right (range integer 1 5000))
                                   (matches (range integer 0 10000)))
  (:about explain-join-row-estimate)
  (:trials (:normal 150))
  (flet ((estimate (kind)
           (explain-join-row-estimate (list :type kind) left right matches)))
    (and (= (estimate :inner) (max 1 matches))
         (= (estimate :left) (max left matches))
         (= (estimate :right) (max right matches))
         (= (estimate :full) (max (estimate :left) (estimate :right))))))

(cl-spec:defproperty ordered-left-join-replays-duplicates
    ((n (range integer 2 9)) (m (range integer 2 6)))
  (:about make-ordered-left-join-iterator)
  (:trials (:normal 12))
  (let* ((*backend* nil)
         (*query-temp-directory* (uiop:temporary-directory))
         (*statement-resource-usage* (make-statement-resource-usage))
         (*datum-origin-capture* nil)
         (join '(:type :left :left-slot 0 :right-slot 0 :left-width 2 :right-width 2
                 :qual (:binop "=" (:col 1 :type :int4) (:col 3 :type :int8) :type :bool)))
         (left (append (list #(-1 0)) (loop for i below n collect (vector 2 i))
                       (list #(3 9) (vector +null+ 10))))
         (right (append (list (vector +null+ 0) #(1 0))
                        (loop for i below m collect (vector 2 i)) (list #(5 0))))
         (expected (append (list (vector -1 0 +null+ +null+))
                           (loop for i below m append (loop for j below n collect (vector 2 j 2 i)))
                           (list (vector 3 9 +null+ +null+) (vector +null+ 10 +null+ +null+)))))
    (flet ((source (rows id)
             (make-sql-iterator (lambda () (when rows (values (pop rows) t nil nil (vector id)))))))
      (loop for budget in '(64 65536)
            always (let ((*query-work-memory-bytes* budget))
                     (with-query-temp-files ()
                                            (let ((reader (make-ordered-left-join-iterator join (source left 1) (source right 2) nil)))
                                              (unwind-protect
                                                   (and (loop for row in expected
                                                              always (multiple-value-bind (actual present origins toast presence)
                                                                         (sql-iterator-next reader)
                                                                       (declare (ignore origins toast))
                                                                       (and present (equalp actual row)
                                                                            (equalp presence (if (eq +null+ (aref row 2)) #(1) #(1 2))))))
                                                        (not (nth-value 1 (sql-iterator-next reader))))
                                                (close-sql-iterator reader)))))))))

(rove:deftest ordered-left-join-boundaries
    (unit-check-property 'ordered-left-join-replays-duplicates)
  (let* ((outer (list :seq-scan 0 91010))
         (inner (list :index-scan 1 91011 91013 nil nil nil :forward))
         (tree (list :merge-join (list :type :left) (list :sort nil outer :merge-input) inner))
         (plan (%make-query-plan :physical tree))
         (relations (list (list :table (make-pg-class :oid 91010))
                          (list :table (make-pg-class :oid 91011) :path (make-select-scan-path)))))
    (reconcile-query-plan-access-paths plan relations)
    (rove:ok (eq :nested-loop-join (first tree)))
    (rove:ok (eq outer (third tree)))
    (rove:ok (eq :seq-scan (first inner)))))

(rove:deftest join-estimates-use-distinct-cross-input-keys
    (unit-check-property 'join-estimate-preserves-outer-sides)
  (let* ((a '(:binop "=" (:col 4 :type :int4) (:col 1 :type :int4) :type :bool))
         (b '(:binop "=" (:col 2 :type :int8) (:col 3 :type :int8) :type :bool))
         (residual '(:binop "<" (:col 2 :type :int8) (:col 3 :type :int8) :type :bool))
         (join (list :left-width 2 :right-width 2 :qual (list :and a (list :and b a)))))
    (rove:ok (equal (planner-equality-key-pairs join nil) '((0 . 1) (1 . 0))))
    (setf (getf join :qual) (list :and (getf join :qual) residual))
    (rove:ok (null (planner-equality-key-pairs join nil)))
    (rove:ok (equal (planner-equality-key-pairs join (hash-join-key-slots join))
                    '((0 . 1) (1 . 0))))))

(cl-spec:defproperty bound-hash-keys-recheck-every-component
    ((key (range integer -50000 50000)) (slot (range integer 0 3)))
  (:about bind-hash-join-key-test)
  (:trials (:normal 64))
  (let* ((other (- 3 slot))
         (left (make-array 5 :initial-element +null+))
         (right (make-array 5 :initial-element +null+))
         (single (bind-hash-join-key-test (vector slot) (vector other) #(:numeric)))
         (both (bind-hash-join-key-test (vector slot 4) (vector other 4) #(:numeric :text))))
    (setf (svref left slot) key (svref right other) (make-sql-decimal (* key 100) 2)
          (svref left 4) "a" (svref right 4) "A")
    (and (funcall single left right)
         (not (funcall both left right))
         (progn (setf (svref right 4) "a") (funcall both left right))
         (loop for value in (list (1+ key) +null+)
               do (setf (svref right other) value)
               never (or (funcall single left right) (funcall both left right))))))

(cl-spec:defproperty computed-hash-keys-use-input-local-slots
    ((n (range integer -50000 50000)))
  (:about computed-hash-key-pair)
  (:trials (:normal 64))
  (let* ((qual '(:binop "=" (:binop "+" (:col 4 :type :int4) (:const 1 :type :int4) :type :int4)
                 (:col 1 :type :int8) :type :bool))
         (join (list :left-width 2 :right-width 2 :qual qual))
         (keys (hash-join-key-slots join t))
         (left (bind-hash-input-keys (first keys)))
         (right (bind-hash-input-keys (second keys)))
         (types (third keys))
         (test (bind-hash-join-key-test left right types))
         (swapped (bind-hash-join-key-test right left types))
         (a (vector (1+ n) n))
         (b (vector (1+ n) n)))
    (and (= 4 (second (third (third qual))))
         (= (hash-join-row-hash a left types) (hash-join-row-hash b right types))
         (funcall test a b) (funcall swapped b a)
         (not (funcall test a (vector n (1- n))))
         (not (funcall swapped (vector n +null+) a))
         (null (hash-join-row-hash (vector n +null+) right types)))))

(cl-spec:defproperty factored-integer-join-preserves-matches
    ((n (range integer -50000 50000)))
  (:about factor-hash-equality)
  (:trials (:normal 64))
  (let* ((exp '(:binop "+" (:col 1 :type :int4) (:const 1 :type :int4) :type :int4))
         (keys (list #(1 1) (vector exp 1) #(:int8 :int8)))
         (shared (vector n (1+ n))))
    (multiple-value-bind (reduced left right) (factor-hash-equality keys)
      (let ((filter (bind-implied-hash-equality right))
            (original (bind-hash-join-key-test (first keys) (bind-hash-input-keys (second keys)) (third keys)))
            (match (apply #'bind-hash-join-key-test reduced)))
        (and (null left) (equalp reduced '(#(1) #(1) #(:int8)))
             (loop for row in (list (vector n (1+ n)) (vector (1+ n) (1+ n))
                                    (vector n n) (vector +null+ (1+ n))
                                    (vector n +null+) (vector n (1- n)))
                   always (eq (funcall original shared row)
                              (and (funcall filter row) (funcall match shared row)))))))))

(rove:deftest implied-equality-preserves-null-hash-short-circuit
    (let* ((divide '(:binop "/" (:const 1 :type :int4) (:col 1 :type :int4) :type :int4))
           (keys (list #(0 0) (vector 1 divide) #(:int4 :int4)))
           (filter (nth-value 2 (factor-hash-equality keys)))
           (test (bind-implied-hash-equality filter)))
      (rove:ok (not (funcall test (vector 0 +null+))))
      (rove:ok (funcall test #(1 1)))
      (rove:ok (null (nth-value 2 (factor-hash-equality
                                   (list #(0 1) (vector 1 divide) #(:int4 :int4))))))))

(rove:deftest hash-join-rechecks-bound-keys
    (unit-check-property 'bound-hash-keys-recheck-every-component)
  (unit-check-property 'computed-hash-keys-use-input-local-slots)
  (unit-check-property 'factored-integer-join-preserves-matches)
  (let* ((a '(:col 1 :type :int4)) (b '(:col 3 :type :int4))
                                   (join (list :left-width 2 :right-width 1))
                                   (term (list :binop "=" a (list :binop "+" b b :type :int4) :type :bool)))
    (setf (getf join :qual) term)
    (rove:ok (null (hash-join-key-slots join)))
    (rove:ok (hash-join-key-slots join t))
    (dolist (other (list a b '(:parameter 1 :type :int4) '(:col 4 :type :int4)))
      (let ((mixed (list :binop "+" a other :type :int4)))
        (setf (getf join :qual) (list :binop "=" a mixed :type :bool))
        (rove:ok (null (hash-join-key-slots join t)))))))

(cl-spec:defproperty borrowed-column-equality-matches-on
    ((n (range integer 0 255)) (m (range integer 0 255))
                               (code (member 65 937 20013 129417)))
  (:about bind-joined-column-equality)
  (:trials (:normal 64))
  (flet ((uuid (x)
           (sql-uuid-from-octets (make-array 16 :element-type '(unsigned-byte 8) :initial-element x)))
         (check (a b x y)
           (let* ((qual (list :binop "=" (list :col 3 :type b) (list :col 1 :type a) :type :bool))
                  (test (bind-joined-column-equality qual)))
             (and test
                  (loop for row in (list (vector x 0 y) (vector x 0 x) (vector +null+ 0 y)
                                         (vector x 0 +null+) (vector +null+ 0 +null+))
                        always (eq (true-p (eval-expr qual row)) (funcall test row)))))))
    (and (check :text :varchar (make-string n :initial-element (code-char code))
                (make-string m :initial-element (code-char code)))
         (check :uuid :uuid (uuid n) (uuid m))
         (check :numeric :numeric n (make-sql-decimal (* n 100) 2)))))

(rove:deftest join-row-borrowing-requires-a-direct-comparison
    (unit-check-property 'borrowed-column-equality-matches-on)
  (let* ((a '(:col 1 :type :text)) (b '(:col 2 :type :varchar))
                                   (qual (list :binop "=" a b :type :bool))
                                   (identity (list :func "identity" (list a) :type :text :portal-inline-identity-p t)))
    (flet ((mode (test reuse &optional prefix)
             (nth-value 1 (bind-select-join-pair (list :qual test :qual-prefix-width prefix) reuse))))
      (rove:ok (eq :read-only (mode qual t)))
      (rove:ok (eq :copy-slots (mode qual nil)))
      (rove:ok (eq :copy-slots (mode qual t 1)))
      (rove:ok (eq :copy-slots (mode (list :binop "=" identity b :type :bool) t)))
      (rove:ok (eq :copy-slots (mode (list :indeterminate-comparison "=" a b :type :bool) t))))))

(rove:deftest hash-join-uses-compatible-equality-families
    (flet ((keys (left right)
             (let ((on (list :binop "=" (list :col 2 :type right) (list :col 1 :type left) :type :bool)))
               (merge-hash-join-keys (list :on on) 1 1))))
      (dolist (left '(:int2 :int4 :int8))
        (dolist (right '(:int2 :int4 :int8))
          (let ((types (third (keys left right))))
            (rove:ok (equalp types (vector (if (eq left right) left :int8)))))))
      (rove:ok (equalp (keys :text :varchar) '(#(0) #(0) #(:text))))
      (rove:ng (keys :int4 :oid))
      (rove:ng (keys :int8 :numeric))
      (rove:ng (keys :float4 :float8))))

(rove:deftest hash-join-separates-keys-from-residuals
    (let* ((key '(:binop "=" (:col 3 :type :int4) (:col 1 :type :int4) :type :bool))
           (test '(:binop "<" (:col 2 :type :int4) (:col 4 :type :int4) :type :bool))
           (same-side '(:binop "=" (:col 1 :type :int4) (:col 2 :type :int4) :type :bool))
           (disjunction (list :or key test :type :bool))
           (qual (list :and (list :and same-side key :type :bool) disjunction :type :bool)))
      (flet ((split (on)
               (hash-join-key-slots (list :left-width 2 :right-width 2 :qual on))))
        (multiple-value-bind (keys residual) (split qual)
          (rove:ok (equalp keys '(#(0) #(0) #(:int4))))
          (rove:ok (equal residual (list :and same-side disjunction :type :bool))))
        (multiple-value-bind (keys residual) (split (list :and key test :type :bool))
          (rove:ok keys)
          (let ((accept (bind-integer-row-comparison residual)))
            (rove:ok (funcall accept #(1 2 1 3)))
            (rove:ng (funcall accept #(1 3 1 2)))
            (rove:ng (funcall accept (vector 1 +null+ 1 3))))))
      (rove:ok (merge-hash-join-keys (list :on key) 2 2))
      (rove:ng (merge-hash-join-keys (list :on qual) 2 2))))

(cl-spec:defproperty reordered-range-counts-match-replay
    ((key (range integer -1000000 1000000)))
  (:about bind-range-join-count)
  (:trials (:normal 24))
  (let* ((values (list key key (- key) +null+ 0 -9223372036854775808 9223372036854775807))
         (input (copy-list values))
         (store (make-query-replay-store
                 (make-sql-iterator (lambda () (when input (values (vector (pop input)) t))))
                 65536 nil t)))
    (unwind-protect
         (progn
           (ensure-query-replay-row store nil)
           (loop for op in '("<" "<=" ">" ">=" "=" "<>")
                 for compare in (list #'< #'<= #'> #'>= #'= #'/=)
                 for qual = (list :binop op '(:col 1 :type :int8) '(:col 2 :type :int8) :type :bool)
                 for join = (list :left-width 1 :right-width 1 :reordered t :right-offset 0 :qual qual)
                 for probe = (bind-range-join-count join store)
                 always (and probe
                             (loop for outer in values
                                   always (= (funcall probe (vector +null+ outer))
                                             (count-if (lambda (inner)
                                                         (and (integerp inner) (integerp outer)
                                                              (funcall compare inner outer)))
                                                       values))))))
      (close-query-replay-store store))))

(cl-spec:defproperty integer-call-range-counts-match-replay
    ((key (range integer -1000000 1000000)))
  (:about bind-range-join-count)
  (:trials (:normal 24))
  (let* ((values (list key key (- key) +null+ 0 -7 13))
         (input (copy-list values))
         (store (make-query-replay-store
                 (make-sql-iterator (lambda () (when input (values (vector (pop input)) t))))
                 65536 nil t))
         (qual '(:binop "<" (:func "abs" ((:col 1 :type :int8))
                             :type :int8 :builtin-argument-types (:int8))
                 (:func "gcd" ((:col 2 :type :int8) (:const 21 :type :int8))
                  :type :int8 :builtin-argument-types (:int8 :int8)) :type :bool))
         (join (list :left-width 1 :right-width 1 :qual qual)))
    (unwind-protect
         (progn
           (ensure-query-replay-row store nil)
           (let ((probe (bind-range-join-count join store)))
             (and probe
                  (loop for outer in values
                        always (= (funcall probe (vector outer))
                                  (count-if (lambda (inner)
                                              (and (integerp inner) (integerp outer)
                                                   (< (abs outer) (gcd inner 21))))
                                            values))))))
      (close-query-replay-store store))))

(rove:deftest range-count-obeys-reordered-bounds
    (unit-check-property 'reordered-range-counts-match-replay)
  (unit-check-property 'integer-call-range-counts-match-replay))

(rove:deftest range-count-requires-resident-keys-and-spare-memory
    (let ((*backend* nil)
          (*query-temp-directory* (uiop:temporary-directory))
          (join '(:left-width 1 :right-width 1
                  :qual (:binop "<" (:col 1 :type :int4) (:col 2 :type :int4) :type :bool))))
      (with-query-temp-files ()
                             (dolist (limit '(1 65536))
                               (let* ((input (list (vector +null+)))
                                      (store (make-query-replay-store
                                              (make-sql-iterator (lambda () (when input (values (pop input) t))))
                                              limit nil t))
                                      (spool (query-replay-store-spool store)))
                                 (unwind-protect
                                      (progn
                                        (ensure-query-replay-row store nil)
                                        (if (= limit 1)
                                            (rove:ok (query-row-spool-pathname spool))
                                            (progn
                                              (rove:ok (zerop (funcall (bind-range-join-count join store) #(1))))
                                              (setf (query-row-spool-memory-limit spool) (query-row-spool-memory-bytes spool))))
                                        (rove:ng (bind-range-join-count join store)))
                                   (close-query-replay-store store)))))))

(rove:deftest full-join-restores-scan-presence-across-rewinds
    (let ((*backend* nil)
          (*datum-origin-capture* nil)
          (*query-temp-directory* (uiop:temporary-directory))
          (join '(:type :full :left-width 1 :right-width 1
                  :qual (:binop "=" (:binop "+" (:col 1 :type :int4) (:const 0 :type :int4) :type :int4)
                         (:col 2 :type :int4) :type :bool))))
      (flet ((scan (rows presence)
               (make-sql-iterator
                (lambda () (when rows (values (vector (pop rows)) t nil nil presence))))))
        (dolist (*query-work-memory-bytes* '(1 65536))
          (with-query-temp-files ()
                                 (let ((iterator (make-nested-loop-iterator
                                                  join (scan '(1 2) #(11)) (scan '(2 3) #(12))
                                                  nil nil t nil #(12))))
                                   (unwind-protect
                                        (progn
                                          (dolist (expected (list (list (vector 1 +null+) #(11))
                                                                  (list #(2 2) #(11 12))
                                                                  (list (vector +null+ 3) #(12))))
                                            (multiple-value-bind (row present origins toast presence) (sql-iterator-next iterator)
                                              (declare (ignore origins toast))
                                              (rove:ok (and present (equalp row (first expected))
                                                            (equalp presence (second expected))))))
                                          (rove:ng (nth-value 1 (sql-iterator-next iterator))))
                                     (close-sql-iterator iterator))))))))

(rove:deftest test-lazy-join-skips-inner-for-empty-outer
    (let ((right-opened 0)
          (emitted 0))
      (let ((iterator
              (make-nested-loop-iterator
               (list :type :cross :qual '(:bool t) :left-width 1 :right-width 1)
               (make-sql-iterator (lambda () (values nil nil)))
               (make-sql-iterator (lambda () (incf right-opened) (values #(9) t))))))
        (unwind-protect
             (map-sql-iterator iterator (lambda (row) (declare (ignore row)) (incf emitted)))
          (close-sql-iterator iterator)))
      (rove:ok (zerop right-opened)
               "empty outer input never opens the inner stream")
      (rove:ok (zerop emitted)
               "empty CROSS JOIN emits no rows")))

(cl-spec:defproperty nested-loop-replays-mixed-spill-frames
    ((key (range integer -1000000 1000000)) (outer-count (range integer 2 5)))
  (:about make-nested-loop-iterator)
  (:trials (:normal 12))
  (let* ((*backend* nil)
         (*datum-origin-capture* nil)
         (*query-temp-directory* (uiop:temporary-directory))
         (*query-work-memory-bytes* 1)
         (wide (make-string (1+ +query-sort-spill-buffer-size+) :initial-element #\東))
         (inner-values (list key wide +null+ (- key)))
         (left 0)
         (right (list key (copy-seq wide) +null+ (- key)))
         (join (list :type :cross :qual '(:bool t) :left-width 1 :right-width 1)))
    (with-query-temp-files ()
                           (let ((iterator
                                   (make-nested-loop-iterator
                                    join
                                    (make-sql-iterator
                                     (lambda () (when (< left outer-count) (values (vector (incf left)) t nil nil #(11)))))
                                    (make-sql-iterator
                                     (lambda () (when right (values (vector (pop right)) t nil nil #(12))))))))
                             (unwind-protect
                                  (progn
                                    (loop for index from 1 to outer-count
                                          do (dolist (expected inner-values)
                                               (multiple-value-bind (row present origins toast presence) (sql-iterator-next iterator)
                                                 (declare (ignore origins toast))
                                                 (assert (and present (equalp presence #(11 12)) (= index (svref row 0))
                                                              (equal expected (svref row 1))))
                                                 (when (stringp expected) (setf (char (svref row 1) 0) #\x)))))
                                    (not (nth-value 1 (sql-iterator-next iterator))))
                               (close-sql-iterator iterator))))))

(rove:deftest nested-loop-replays-wide-values-between-compact-rows
    (unit-check-property 'nested-loop-replays-mixed-spill-frames))

(cl-spec:defproperty nested-loop-replay-keeps-inner-values-private
    ((key (range integer -1000000 1000000)) (outer-count (range integer 2 6)))
  (:about make-nested-loop-iterator)
  (:trials (:normal 12))
  (let* ((*backend* nil)
         (*query-work-memory-bytes* (* 4 1024 1024))
         (left 0)
         (right (list key +null+ (copy-seq "text") (vector key)))
         (join '(:type :inner :qual (:bool t) :reordered t :right-offset 0
                 :left-width 1 :right-width 1)))
    (with-query-temp-files ()
                           (let ((iterator
                                   (make-nested-loop-iterator
                                    join
                                    (make-sql-iterator
                                     (lambda () (when (< left outer-count)
                                                  (values (vector +null+ (incf left)) t nil nil #(2)))))
                                    (make-sql-iterator
                                     (lambda () (when right (values (vector (pop right)) t nil nil #(1))))))))
                             (unwind-protect
                                  (progn
                                    (loop for index from 1 to outer-count
                                          do (dolist (expected (list key +null+ "text" (vector key)))
                                               (multiple-value-bind (row present origins toast presence) (sql-iterator-next iterator)
                                                 (declare (ignore origins toast))
                                                 (assert (and present (equalp row (vector expected index))
                                                              (equalp presence #(2 1))))
                                                 (let ((value (svref row 0)))
                                                   (cond ((stringp value) (setf (char value 0) #\X))
                                                         ((simple-vector-p value) (setf (svref value 0) :changed))))
                                                 (fill row :changed))))
                                    (not (nth-value 1 (sql-iterator-next iterator))))
                               (close-sql-iterator iterator))))))

(cl-spec:defproperty lateral-replay-preserves-owned-results
    ((key (range integer -1000000 1000000)) (matches (range integer 0 4)))
  (:about make-lateral-join-iterator)
  (:trials (:normal 16))
  (let* ((*backend* nil) (*query-work-memory-bytes* 65536)
                         (join '(:type :left :qual (:bool t) :left-width 2 :right-width 1))
                         (index 0) (opens 0) (closes 0))
    (with-query-temp-files ()
                           (let ((iterator
                                   (make-lateral-join-iterator
                                    join
                                    (make-sql-iterator
                                     (lambda () (when (< index 4)
                                                  (values (vector key (incf index)) t nil nil #(1)))))
                                    (lambda (left origins presence)
                                      (declare (ignore left origins presence))
                                      (incf opens)
                                      (let ((n 0))
                                        (make-sql-iterator
                                         (lambda () (when (< n matches)
                                                      (values (vector (write-to-string (incf n))) t nil nil #(2))))
                                         (lambda () (incf closes)))))
                                    nil 0)))
                             (unwind-protect
                                  (progn
                                    (loop for i from 1 to 4 do
                                      (loop for j from 1 to (max matches 1) do
                                        (multiple-value-bind (row present origins toast presence) (sql-iterator-next iterator)
                                          (declare (ignore origins toast))
                                          (assert (and present (= key (svref row 0)) (= i (svref row 1))))
                                          (if (zerop matches)
                                              (assert (and (eq (svref row 2) +null+) (equalp presence #(1))))
                                              (progn
                                                (assert (and (equal (svref row 2) (write-to-string j))
                                                             (equalp presence #(1 2))))
                                                (setf (char (svref row 2) 0) #\X))))))
                                    (and (not (nth-value 1 (sql-iterator-next iterator))) (= opens closes 1)))
                               (close-sql-iterator iterator))))))

(rove:deftest direct-equality-replay-borrows-only-for-scalar-consumers
    (let ((*backend* nil) (*query-work-memory-bytes* 65536)
                          (join '(:type :left :left-width 1 :right-width 1
                                  :qual (:binop "=" (:col 1 :type :text) (:col 2 :type :varchar) :type :bool))))
      (dolist (reuse '(nil t))
        (let* ((remaining 4) (opens 0)
                             (outer (make-sql-iterator
                                     (lambda ()
                                       (when (plusp remaining)
                                         (decf remaining)
                                         (values (vector (copy-seq "λA")) t nil nil #(1))))))
                             (iterator
                               (make-lateral-join-iterator
                                join outer
                                (lambda (row origins presence)
                                  (declare (ignore row origins presence))
                                  (incf opens)
                                  (let ((keys (list "λa" "λA")))
                                    (make-sql-iterator (lambda ()
                                                         (when keys (values (vector (copy-seq (pop keys))) t nil nil #(2)))))))
                                nil 0 :direct reuse)))
          (unwind-protect
               (progn
                 (dotimes (i 4)
                   (let ((row (sql-iterator-next iterator)))
                     (rove:ok (string= "λA" (aref row 1)))
                     (when (>= i 2)
                       (rove:ok (eq reuse (eq (aref row 0) (aref row 1))))
                       (unless reuse (fill (aref row 1) #\x)))))
                 (rove:ok (not (nth-value 1 (sql-iterator-next iterator))))
                 (rove:ok (= opens 2)))
            (close-sql-iterator iterator))))))

(rove:deftest lateral-join-replays-complete-results
    (unit-check-property 'lateral-replay-preserves-owned-results))

(rove:deftest unmatched-join-slot-ownership-and-origins
    (let ((*datum-origin-capture* t) (presence #(42)) (origin (gensym)))
      (dolist (reuse '(nil t))
        (multiple-value-bind (qualify mode extend)
            (bind-select-join-pair '(:type :full :qual (:bool t)) reuse)
          (declare (ignore qualify mode))
          (multiple-value-bind (left present origins toast sources)
              (funcall extend #(7) (vector origin) presence (vector +null+ +null+) nil)
            (rove:ok (and present (null toast) (eq sources presence)))
            (rove:ok (equalp left (vector 7 +null+ +null+)))
            (rove:ok (equalp origins (vector origin nil nil)))
            (multiple-value-bind (right found padded)
                (funcall extend #(8 9) (vector nil origin) presence (vector +null+) t)
              (rove:ok (and found (equalp right (vector +null+ 8 9))))
              (rove:ok (equalp padded (vector nil nil origin)))
              (rove:ok (eq reuse (eq left right)))
              (unless reuse (rove:ok (equalp left (vector 7 +null+ +null+))))))))))

(rove:deftest scalar-lateral-replay-refreshes-borrowed-rows
    (let* ((*backend* nil) (*query-work-memory-bytes* 65536)
                           (join '(:type :left :qual (:bool t :type :bool :typmod -1) :left-width 2 :right-width 1))
                           (keys (list 7 8 7 9 7)) (left (vector nil nil)) (opens 0))
      (with-query-temp-files ()
                             (let ((iterator
                                     (make-lateral-join-iterator
                                      join
                                      (make-sql-iterator
                                       (lambda ()
                                         (when keys
                                           (setf (svref left 0) (pop keys) (svref left 1) (length keys))
                                           (values left t nil nil #(1)))))
                                      (lambda (outer origins presence)
                                        (declare (ignore origins presence))
                                        (incf opens)
                                        (let ((value (unless (= (svref outer 0) 9) (write-to-string (svref outer 0)))))
                                          (make-sql-iterator
                                           (lambda ()
                                             (when value (values (vector (shiftf value nil)) t nil nil #(2)))))))
                                      nil 0 nil t))
                                   (first-row nil) (first-hit nil))
                               (unwind-protect
                                    (progn
                                      (dolist (expected (list #(7 4 "7") #(8 3 "8") #(7 2 "7")
                                                              (vector 9 1 +null+) #(7 0 "7")))
                                        (multiple-value-bind (row present) (sql-iterator-next iterator)
                                          (rove:ok (and present (equalp row expected)))
                                          (unless first-row (setf first-row row))
                                          (case (svref expected 1)
                                            (2 (setf first-hit (svref row 2)))
                                            (0 (rove:ok (eq first-hit (svref row 2)))))
                                          (rove:ok (eq first-row row))))
                                      (rove:ok (not (nth-value 1 (sql-iterator-next iterator))))
                                      (rove:ok (= opens 3)))
                                 (close-sql-iterator iterator))))))

(rove:deftest join-memo-replays-repeated-text-within-budget
    ;; A packed key and two rows fit only if the matching field is omitted.
    (dolist (borrow '(nil t))
      (let* ((*backend* nil) (*query-work-memory-bytes* 1024)
                             (key (make-string 127 :element-type 'character :initial-element #\λ))
                             (keys (loop repeat 3 collect (copy-seq key)))
                             (opens 0)
                             (join '(:type :inner :qual (:bool t :type :bool :typmod -1) :left-width 1 :right-width 2)))
        (with-query-temp-files ()
                               (let ((iterator
                                       (make-lateral-join-iterator
                                        join
                                        (make-sql-iterator
                                         (lambda () (when keys (values (vector (pop keys)) t nil nil #(1)))))
                                        (lambda (outer origins presence)
                                          (declare (ignore origins presence))
                                          (incf opens)
                                          (let ((rows (list (vector 1 (copy-seq "other"))
                                                            (vector 2 (copy-seq (svref outer 0))))))
                                            (make-sql-iterator
                                             (lambda () (when rows (values (pop rows) t nil nil #(2)))))))
                                        nil 0 nil borrow)))
                                 (unwind-protect
                                      (progn
                                        (dotimes (i 3)
                                          (loop for value in (list "other" key) for n from 1
                                                do (multiple-value-bind (row present) (sql-iterator-next iterator)
                                                     (rove:ok (and present (= n (svref row 1))
                                                                   (string= value (svref row 2))))
                                                     (unless borrow
                                                       (setf (char (svref row 2) 0) #\X)
                                                       (when (= n 1)
                                                         (setf (char (svref row 0) 0) #\Y))))))
                                        (rove:ok (not (nth-value 1 (sql-iterator-next iterator))))
                                        (rove:ok (= opens 1)))
                                   (close-sql-iterator iterator)))))))

(rove:deftest join-memo-rejects-incomplete-and-oversized-results
    (let ((*backend* nil) (*query-work-memory-bytes* 1024))
      (multiple-value-bind (probe remember complete) (make-join-memo-probe 0)
        (rove:ok (null (funcall probe #(7))))
        (funcall remember #(42) nil #(1))
        (rove:ok (null (funcall probe #(7))))
        (funcall remember #(42) nil #(1))
        (funcall remember (vector (make-string 2048)) nil #(1))
        (funcall complete)
        (rove:ok (null (funcall probe #(7))))
        (funcall complete)
        (rove:ok (join-memo-entry-p (funcall probe #(7))))
        ;; The 1 KiB budget has ten slots. Fill the four-slot cluster
        ;; anchored at 7, then force eviction without accepting a false hit.
        (let ((collisions (loop for k from 8 to 512
                                when (= (mod (sxhash k) 10) (mod (sxhash 7) 10))
                                  collect k)))
          (assert (>= (length collisions) 4))
          (dolist (k (subseq collisions 0 3))
            (rove:ok (null (funcall probe (vector k))))
            (funcall complete))
          (rove:ok (join-memo-entry-p (funcall probe #(7))))
          (rove:ok (null (funcall probe (vector (fourth collisions)))))
          ;; The aborted fill leaves the home slot vacant before a live entry.
          (funcall remember (vector (make-string 2048)) nil #(1))
          (funcall complete)
          (rove:ok (join-memo-entry-p (funcall probe (vector (first collisions)))))
          (rove:ok (null (funcall probe #(7)))))
        (rove:ok (null (funcall probe #("origin"))))
        (funcall remember #(1) #(origin) #(1))
        (funcall complete)
        (rove:ok (null (funcall probe #("origin")))))))

(rove:deftest join-memo-owns-wide-text-within-budget
    ;; The 1 KiB cache can hold the result with a two-byte key, but a copy
    ;; of all 256 full-width characters alone exceeds the entire budget.
    (let* ((*backend* nil) (*query-work-memory-bytes* 1024)
                           (key (make-string 256 :initial-element #\漢))
                           (original (copy-seq key)))
      (multiple-value-bind (probe remember complete) (make-join-memo-probe 0)
        (rove:ok (null (funcall probe (vector key))))
        (funcall remember #(9) nil #(1))
        (funcall complete)
        (setf (char key 255) #\字)
        (let ((hit (funcall probe (vector original))))
          (rove:ok (and hit (equalp (join-memo-entry-rows hit) '(#(9)))))
          (when hit
            (rove:ok (not (join-memo-key-equal key (join-memo-entry-key hit))))))
        (rove:ok (null (funcall probe (vector key))))
        ;; The original entry still occupies the budget. Even an empty
        ;; result for the changed key cannot be retained alongside it.
        (funcall complete)
        (rove:ok (null (funcall probe (vector key))))
        (rove:ok (join-memo-entry-p (funcall probe (vector original)))))
      (setf (char key 255) (code-char #x1f600))
      (rove:ok (null (begin-join-memo-entry key 1024)))
      (let ((stored (join-memo-entry-key (begin-join-memo-entry key 2048))))
        (rove:ok (join-memo-key-equal key stored))
        (setf (char key 255) (code-char #xf600))
        (rove:ok (not (join-memo-key-equal key stored))))))

(cl-spec:defproperty join-memo-shared-key-equality
    ((size (range integer 80 192)) (width (range integer 0 15))
                                   (split (range integer 0 192)) (removed (range integer 0 7))
                                   (code (member 233 20013 129417)) (position (range integer 0 207)))
  (:about begin-join-memo-entry join-memo-key-equal copy-join-memo-key)
  (:trials (:normal 96))
  (let* ((shared (make-string size :element-type 'character :initial-element (code-char code)))
         (start (min split size))
         (left (subseq shared 0 start))
         (right (subseq shared start))
         (sample (concatenate 'string left (make-string removed :initial-element #\y) right))
         (key (concatenate 'string left (make-string width :initial-element #\x) right))
         (entry (begin-join-memo-entry key 2048 sample))
         (stored (join-memo-entry-key entry))
         (minimum (+ 96 (* 2 +query-spill-vector-overhead+) (* 4 width)))
         (tight (begin-join-memo-entry key minimum sample))
         (original (copy-seq key)))
    (setf (char key (mod position (length key))) #\Z)
    (and (join-memo-text-key-p stored)
         ;; A generous budget must not retain either shared end.
         (= (join-memo-entry-bytes entry) minimum)
         (join-memo-key-equal original stored)
         (string= original (copy-join-memo-key stored))
         (not (join-memo-key-equal key stored))
         (not (join-memo-key-equal (subseq original 1) stored))
         (not (join-memo-key-equal (concatenate 'string original "x") stored))
         tight (= (join-memo-entry-bytes tight) minimum)
         (join-memo-key-equal original (join-memo-entry-key tight))
         (null (begin-join-memo-entry original (1- minimum) sample)))))

(cl-spec:defproperty join-memo-string-representations
    ((size (range integer 0 257)) (offset (range integer 0 9))
                                  (code (range integer 0 127)))
  (:about join-memo-string-hash)
  (:trials (:normal 96))
  (let* ((base (make-string size :element-type 'base-char))
         (wide (make-string size :element-type 'character))
         (storage (make-string (+ size offset 1) :element-type 'character :initial-element #\λ))
         (view (make-array (1+ size) :element-type 'character :displaced-to storage
                                     :displaced-index-offset offset :fill-pointer size)))
    (dotimes (i size)
      (setf (char base i) (code-char (mod (+ code i) 128))))
    (replace wide base)
    (replace view base)
    (and (= (join-memo-string-hash base) (join-memo-string-hash wide)
            (join-memo-string-hash view))
         (or (zerop size)
             (let ((i (mod code size)))
               (setf (char wide i) #\🦉 (char view i) #\🦉)
               (= (join-memo-string-hash wide) (join-memo-string-hash view)))))))

(rove:deftest join-memo-string-probes-use-logical-contents
    (unit-check-property 'join-memo-string-representations)
  (let ((*backend* nil) (*query-work-memory-bytes* 65536))
    (dolist (n '(31 32 33 34 35 127))
      (multiple-value-bind (probe remember complete) (make-join-memo-probe 0 :direct)
        (let ((base (make-string n :element-type 'base-char :initial-element #\a))
              (wide (make-string n :element-type 'character :initial-element #\a)))
          ;; Direct scans admit a key on its second occurrence.
          (dotimes (i 2)
            (rove:ok (null (funcall probe (vector base))))
            (funcall remember (vector i) nil #(1))
            (funcall complete))
          (let ((hit (funcall probe (vector wide))))
            (rove:ok (and hit (equalp (join-memo-entry-rows hit) '(#(1)))))
            (rove:ok (eq hit (funcall probe (vector base)))))
          (setf (char wide (1- n)) #\λ)
          (rove:ok (null (funcall probe (vector wide)))))))))

(rove:deftest join-memo-owns-shared-text-prefix
    (let ((data (cl-spec:result-data (cl-spec:run-property 'join-memo-shared-key-equality :seed 541))))
      (rove:ok (eq :passed (getf data :status)) (format nil "~s" data)))
  ;; The packed key and its row fit with 16 bytes left. A shared
  ;; sample chosen before seeing the row would prevent this hit.
  (let* ((*backend* nil) (*query-work-memory-bytes* 65536)
                         (key (make-string 120 :element-type 'character :initial-element #\字))
                         (row (vector (make-string 59400 :element-type 'base-char :initial-element #\a))))
    (multiple-value-bind (probe remember complete) (make-join-memo-probe 0)
      (funcall probe (vector key))
      (funcall remember row nil #(1))
      (funcall complete)
      (let ((hit (funcall probe (vector key))))
        (rove:ok (and hit (equalp (join-memo-entry-rows hit) (list row)))))))
  (let* ((*backend* nil) (*query-work-memory-bytes* 65536)
                         (key (make-string 120 :element-type 'character :initial-element #\🦉))
                         (original (copy-seq key)))
    (multiple-value-bind (probe remember complete) (make-join-memo-probe 0)
      ;; An incomplete fill cannot choose the sample for later probes.
      (funcall probe (vector (make-string 120 :initial-element #\字)))
      (funcall remember #(9) #(origin) #(1))
      (funcall complete)
      (dotimes (i 2)
        (setf (char key 119) (code-char (+ 65 i)))
        (rove:ok (null (funcall probe (vector key))))
        (funcall remember (vector i) nil #(1))
        (funcall complete))
      (fill key #\x)
      (dotimes (i 2)
        (setf (char original 119) (code-char (+ 65 i)))
        (let ((hit (funcall probe (vector original))))
          (rove:ok (and hit (or (zerop i) (join-memo-text-key-p (join-memo-entry-key hit)))
                        (equalp (join-memo-entry-rows hit) (list (vector i))))))))))

(cl-spec:defproperty lateral-point-probe-preserves-runtime-key
    ((value (range integer -2147483648 2147483647)) (choice (range integer 0 3)))
  (:about lateral-point-probe-path)
  (:trials (:normal 64))
  (let* ((key '(:col 2 :type :int4))
         (outer (list :outer-ref 1 key :type :int4))
         (column '(:col 1 :type :int4))
         (qual (if (oddp choice) (list :binop "=" column outer)
                   (list :binop "=" outer column)))
         (term (list 1 "=" nil :int4 qual outer))
         (table (make-pg-class :oid 11 :columns (vector (make-pg-column :attnum 1 :type :int4))))
         (index (make-pg-index :oid 12 :table-oid 11 :columns '(1)))
         (range (make-select-index-range :runtime-terms (list term) :equality-count 1))
         (path (make-select-scan-path :kind :index-scan :index index :range range :qual qual))
         (scan (list :index-scan 0 11 12 qual nil nil :forward))
         (row (vector 17 (if (< choice 2) value +null+)))
         (*subquery-outer-frames* (list (make-subquery-parameter-frame row :capture-p nil)))
         (probe (lateral-point-probe-path scan path key)))
    (and probe (equalp (select-scan-index-key table path #())
                       (select-scan-index-key table probe row)))))

(rove:deftest lateral-index-rescan-estimate
    (let* ((outer (list :outer-ref 1 '(:col 3 :type :int4)))
           (term (list 1 "=" nil :int4 nil outer))
           (range (make-select-index-range :runtime-terms (list term) :equality-count 1))
           (table (make-pg-class :oid 11 :name "source"
                                 :statistics (make-pg-table-statistics :row-count 1200)))
           (source (list :offset 2 :width 1 :table table :virtual-p nil))
           (relations (list (list :offset 0 :width 2 :virtual-p t) source)))
      (flet ((loops () (lateral-index-loop-count range relations)))
        (rove:ok (= 1200 (loops)))
        (setf (getf source :virtual-p) t)
        (rove:ok (= 1 (loops)))
        (setf (getf source :virtual-p) nil (second outer) 2)
        (rove:ok (= 1 (loops)))
        (setf (second outer) 1 (select-index-range-runtime-terms range) (list term term))
        (rove:ok (= 1 (loops)))))
  (flet ((cost (matches loops)
           (repeated-index-scan-cost 1000 2 2 1 (/ matches 1000d0) matches loops)))
    (rove:ok (< (cost 1 200) (cost 1 2)))
    (rove:ok (> (cost 1000 200) (+ 2 (* 1000 0.0125d0))))))

(rove:deftest lateral-point-probe-requires-exact-index
    (unit-check-property 'lateral-point-probe-preserves-runtime-key)
  (let* ((key '(:col 1 :type :int4))
         (outer (list :outer-ref 1 key :type :int4))
         (qual (list :binop "=" '(:col 2 :type :int4) outer))
         (scan (list :index-scan 0 11 12 qual nil nil :forward))
         (term (list 2 "=" nil :int4 qual outer))
         (range (make-select-index-range :runtime-terms (list term) :equality-count 1))
         (index (make-pg-index :oid 12 :table-oid 11 :columns '(2)))
         (path (make-select-scan-path :kind :index-scan :index index :range range :qual qual)))
    (flet ((probe () (lateral-point-probe-path scan path key)))
      (rove:ok (probe))
      (rove:ok (null (lateral-point-probe-path scan path '(:col 2 :type :int4))))
      (setf (select-index-range-backward-p range) t)
      (rove:ok (null (probe)))
      (setf (select-index-range-backward-p range) nil
            (pg-index-columns index) '(2 1))
      (rove:ok (null (probe)))
      (setf (pg-index-columns index) '(2)
            (pg-index-predicate index) '(:bool t))
      (rove:ok (null (probe))))))

(cl-spec:defproperty reordered-index-probe-uses-original-slots
    ((start (range integer 0 7)) (width (range integer 1 4)) (slot (range integer 0 14)))
  (:about join-probe-binding)
  (:trials (:normal 128))
  (let* ((*datum-origin-capture* nil)
         (key (list :col (1+ slot) :type :int8))
         (qual (list :binop "=" (list :col (1+ start) :type :int8) key :type :bool))
         (scan (list :index-scan 0 11 12 qual nil key))
         (join (list :reordered t :right-offset start :right-width width :left-width 2))
         (relations (list (list :table (make-pg-class :oid 11) :environment-width 12))))
    (multiple-value-bind (memo kind bound parameter) (join-probe-binding join scan relations)
      (and (null memo)
           (if (and (< slot 12) (not (<= start slot (+ start width -1))))
               (and (eq kind :direct) (eq bound scan) (eq parameter key))
               (not (or kind bound parameter)))))))

(rove:deftest reordered-index-probe-admission
    (unit-check-property 'reordered-index-probe-uses-original-slots)
  (let* ((*datum-origin-capture* nil)
         (key '(:col 1 :type :int4))
         (qual (list :binop "=" key '(:col 2 :type :int4) :type :bool))
         (scan (list :index-scan 0 11 12 qual nil key))
         (join (list :right-offset 1 :left-width 1 :right-width 1))
         (relation (list :table (make-pg-class :oid 11))))
    (flet ((binding () (multiple-value-list (join-probe-binding join scan (list relation)))))
      (rove:ok (equal (binding) (list 0 :direct scan key)))
      (setf (getf join :reordered) t)
      (rove:ok (equal (binding) '(nil)))
      (setf (getf relation :environment-width) 2)
      (rove:ok (equal (binding) (list nil :direct scan key)))
      (let ((*datum-origin-capture* t))
        (rove:ok (equal (binding) '(nil))))
      (setf (getf relation :row-source) #'identity)
      (rove:ok (equal (binding) '(nil))))))

(rove:deftest bound-index-key-reads-current-outer-column
    (let* ((key '(:col 2 :type :int8))
           (index (make-pg-index :oid 12 :table-oid 11 :columns '(1)))
           (path (make-select-scan-path :kind :index-scan :index index :parameter-expr key))
           (table (make-pg-class :oid 11 :name "narrow"
                                 :columns (vector (make-pg-column :attnum 1 :name "n" :type :int2))))
           (reader (bind-join-index-key table path key))
           (row (vector 42 +null+)))
      (rove:ok (null (bind-join-index-key table path '(:col 1 :type :int8))))
      (dolist (value (list -32768 32767 +null+ -32769 32768 0))
        (setf (aref row 1) value)
        (rove:ok (equalp (funcall reader row)
                         (when (typep value '(signed-byte 16))
                           (encode-index-key (list value) '(:int2))))))))

#+(or x86-64 arm64)
(cl-spec:defproperty join-text-sample-requires-identical-heap-bytes
    ((size (range integer 0 160)) (offset (range integer 0 7))
                                  (code (member 65 233 937 20013 129417)))
  (:about matching-heap-text)
  (:trials (:normal 96))
  (let* ((sample (make-heap-text-sample))
         (reader (make-probe-text-reader sample))
         (text (make-string size :initial-element (code-char code)))
         (other (concatenate 'string text "x"))
         (page (string->bytes (concatenate 'string (make-string offset :initial-element #\x) text "!")))
         (value (funcall reader page offset (1- (length page))))
         (columns (vector (make-pg-column :attnum 1 :name "a" :type :text)
                          (make-pg-column :attnum 2 :name "b" :type :varchar)))
         (tuple (form-heap-tuple (vector text other) columns +frozen-xid+ 0 0 0 0)))
    (fill page 0)
    (let ((row (deform-heap-tuple tuple columns :text-sample sample)))
      (and (eq (aref row 0) value) (string= value text)
           (string= (aref row 1) other)
           (equalp (heap-text-sample-octets sample) (string->bytes text))))))

#+(or x86-64 arm64)
(rove:deftest join-probe-key-tracks-current-sample
    (unit-check-property 'join-text-sample-requires-identical-heap-bytes)
  (let* ((key '(:col 1 :type :text))
         (index (make-pg-index :oid 12 :table-oid 11 :columns '(1)))
         (path (make-select-scan-path :kind :index-scan :index index :parameter-expr key))
         (table (make-pg-class :oid 11 :name "words"
                               :columns (vector (make-pg-column :attnum 1 :name "w" :type :varchar))))
         (sample (make-heap-text-sample))
         (reader (make-probe-text-reader sample))
         (encode (bind-join-index-key table path key sample)))
    (dolist (text (list "Ωa" "Ωb" (coerce (list #\a (code-char 0) #\z) 'string) "🦉"))
      (let* ((bytes (string->bytes text))
             (value (funcall reader bytes 0 (length bytes))))
        (fill bytes 0)
        (rove:ok (equalp (funcall encode (vector value)) (encode-index-key (list text) '(:varchar))))
        (rove:ok (equalp (funcall encode #("Ωc")) (encode-index-key '("Ωc") '(:varchar))))
        (rove:ok (null (matching-heap-text sample (string->bytes "Ωc") 0 3)))))
    (rove:ok (rove:signals (funcall reader (make-array 1 :element-type '(unsigned-byte 8) :initial-element 255) 0 1)
                           'sb-int:character-decoding-error))
    (rove:ok (null (heap-text-sample-value sample)))))

(rove:deftest join-index-key-scratch-belongs-to-one-reader
    (let* ((key '(:col 1 :type :varchar))
           (index (make-pg-index :oid 12 :table-oid 11 :columns '(1)))
           (path (make-select-scan-path :kind :index-scan :index index :parameter-expr key))
           (table (make-pg-class :oid 11 :name "words"
                                 :columns (vector (make-pg-column :attnum 1 :name "w" :type :varchar))))
           (reader (bind-join-index-key table path key))
           (other (bind-join-index-key table path key))
           (held (funcall other #("ab")))
           (scratch (funcall reader #("cd"))))
      (rove:ok (not (eq held scratch)))
      (rove:ok (null (funcall reader (vector +null+))))
      (rove:ok (eq scratch (funcall reader #("λ"))))
      (rove:ok (equalp scratch (encode-index-key '("λ") '(:varchar))))
      (let* ((short (funcall reader #("a")))
             (nul (string (code-char 0)))
             (escaped (funcall reader (vector nul))))
        (rove:ok (not (eq short escaped)))
        (rove:ok (equalp escaped (encode-index-key (list nul) '(:varchar)))))
      (let ((small (funcall reader #("abc"))))
        (funcall reader (vector (make-string +blcksz+ :initial-element #\x)))
        (rove:ok (eq small (funcall reader #("def")))))
      (dolist (word (list "" "abc" "𝄞"))
        (rove:ok (equalp (funcall reader (vector word))
                         (encode-index-key (list word) '(:varchar)))))
      (rove:ok (equalp held (encode-index-key '("ab") '(:varchar))))))

(rove:deftest indexed-memo-distinguishes-strided-hashes
    (let* ((*backend* nil) (*query-work-memory-bytes* 1024)
                           (old-bits (* 8 (join-memo-slot-count *query-work-memory-bytes*)))
                           (bits (1- old-bits))
                           ;; Find a pair sharing a home slot and the same three low bits
                           ;; without assuming a particular SBCL hash for integers.
                           (other (loop for i from 2 to 4096
                                        for delta = (- (sxhash i) (sxhash 1))
                                        when (and (zerop (mod delta old-bits))
                                                  (not (zerop (mod delta bits))))
                                          return (vector i))))
      (rove:ok other)
      (when other
        (multiple-value-bind (probe remember complete) (make-join-memo-probe 0 :direct)
          (funcall probe #(1))
          (funcall complete)
          (dotimes (i 2)
            (rove:ok (null (funcall probe other)))
            (funcall remember (vector i) nil #(1))
            (funcall complete))
          (let ((hit (funcall probe other)))
            (rove:ok (and hit (equalp (join-memo-entry-rows hit) '(#(1))))))))))

(cl-spec:defproperty direct-memo-fills-from-analyzed-repeats
    ((groups (range integer 20 100)))
  (:about join-memo-admission-mode)
  (:trials (:normal 12))
  (let* ((*backend* nil)
         (*query-work-memory-bytes* 65536)
         (rows (* 2 groups))
         (table (make-pg-class
                 :oid 41 :statistics
                 (make-pg-table-statistics
                  :row-count rows :sample-count rows
                  :columns (vector (make-pg-column-statistics :distinct-count rows :null-fraction 0d0)
                                   (make-pg-column-statistics :distinct-count groups :null-fraction 0d0)))))
         (relations (list (list :table table)))
         (outer '(:seq-scan 0 41))
         (mode (join-memo-admission-mode :direct 1 outer relations)))
    (and (eq mode :repeating)
         (eq :direct (join-memo-admission-mode :direct 0 outer relations))
         (eq :direct (join-memo-admission-mode :direct 1 (list :filter nil outer) relations))
         (eq :lateral (join-memo-admission-mode :lateral 1 outer relations))
         (eq :direct (join-memo-admission-mode :direct 1 outer
                                               (list (list :table table :row-source #'identity))))
         (let ((*query-work-memory-bytes* 1024))
           (eq :direct (join-memo-admission-mode :direct 1 outer relations)))
         (multiple-value-bind (probe remember complete) (make-join-memo-probe 1 mode)
           (and (null (funcall probe #(7 11)))
                (progn (funcall remember #(11 42) nil #(1))
                       (funcall complete)
                       (let ((hit (funcall probe #(8 11))))
                         (and hit (equalp (join-memo-entry-rows hit) '(#(11 42)))))))))))

(rove:deftest direct-memo-admission-from-statistics
    (unit-check-property 'direct-memo-fills-from-analyzed-repeats)
  (rove:ok (eq :direct (join-memo-admission-mode
                        :direct 0 '(:seq-scan 0 41)
                        (list (list :table (make-pg-class :oid 41)))))))

(rove:deftest repeated-memo-disperses-colliding-keys
    (let* ((*backend* nil)
           (*query-work-memory-bytes* 8192)
           (size (join-memo-slot-count *query-work-memory-bytes*))
           (home (1- size))
           (steps nil)
           ;; Five keys cannot coexist in a four-slot linear cluster.
           ;; Start at the last slot so every secondary probe wraps.
           (keys (loop for i below 65536
                       for hash = (sxhash i)
                       for step = (mod (floor hash size) (floor (1- size) 3))
                       when (and (= home (mod hash size)) (not (member step steps)))
                         collect (vector i) into chosen and do (push step steps)
                       until (= 5 (length steps))
                       finally (return chosen))))
      (rove:ok (= 5 (length keys)))
      (multiple-value-bind (probe remember complete) (make-join-memo-probe 0 :repeating)
        (dolist (key keys)
          (rove:ok (null (funcall probe key)))
          (funcall remember key nil #(1))
          (funcall complete))
        (dolist (key keys)
          (let ((hit (funcall probe key)))
            (rove:ok (and hit (equalp (join-memo-entry-rows hit) (list key)))))))))

(rove:deftest direct-memo-limits-first-probe-admission
    (let* ((*backend* nil) (*query-work-memory-bytes* 65536)
                           (size (join-memo-slot-count *query-work-memory-bytes*))
                           (bits (join-memo-admission-bits size))
                           ;; Keep bitmap aliases and home-slot collisions out of the trial.
                           (keys (loop with homes and marks
                                       for i below 4096
                                       for home = (mod (sxhash i) size)
                                       for mark = (mod (sxhash i) bits)
                                       unless (or (member home homes) (member mark marks))
                                         collect (vector i) into chosen
                                         and do (push home homes) (push mark marks)
                                       until (= (length homes) 7)
                                       finally (return chosen))))
      (rove:ok (= 7 (length keys)))
      (dolist (nonempty '(nil t))
        (multiple-value-bind (probe remember complete) (make-join-memo-probe 0 :direct)
          (flet ((miss (key row)
                   (rove:ok (null (funcall probe key)))
                   (when row (funcall remember row nil #(1)))
                   (funcall complete)))
            (let ((hot (first keys)))
              (miss hot #(0))
              (miss hot (when nonempty #(1)))
              (loop for key in (subseq keys 1 6)
                    do (let ((hit (funcall probe hot)))
                         (rove:ok (and hit (equalp (join-memo-entry-rows hit)
                                                   (when nonempty '(#(1)))))))
                       (miss key key))
              ;; The same hot entry cannot refresh its own window. Empty
              ;; results can be replayed but never trigger early admission.
              (rove:ok (null (funcall probe (sixth keys))))
              ;; A newly replayed entry can open the next window.
              (flet ((check-replay (key)
                       (let ((hit (funcall probe key)))
                         (rove:ok (if nonempty
                                      (and hit (equalp (join-memo-entry-rows hit) (list key)))
                                      (null hit))))))
                (mapc #'check-replay (subseq keys 1 5))
                (miss (seventh keys) (seventh keys))
                (check-replay (seventh keys)))))))))

(rove:deftest indexed-lateral-memo-favors-late-repeats
    (let* ((*backend* nil) (*query-work-memory-bytes* 4096)
                           ;; Keep the two keys on distinct admission bits.
                           (bits (join-memo-admission-bits (join-memo-slot-count *query-work-memory-bytes*)))
                           (late (vector (loop for i from 2 to 512
                                               unless (= (mod (sxhash 1) bits) (mod (sxhash i) bits))
                                                 return i))))
      (rove:ok (integerp (svref late 0)))
      (multiple-value-bind (probe remember complete) (make-join-memo-probe 0 :lateral)
        ;; A single completed fill leaves under 1 KiB available.
        (rove:ok (null (funcall probe #(1))))
        (funcall remember (vector (make-string 660 :initial-element #\字)) nil #(1))
        (funcall complete)
        (rove:ok (join-memo-entry-p (funcall probe #(1))))
        (dotimes (i 2)
          (rove:ok (null (funcall probe late)))
          (funcall remember (vector i) nil #(1))
          (funcall complete))
        (let ((hit (funcall probe late)))
          (rove:ok (and hit (equalp (join-memo-entry-rows hit) '(#(1))))))
        (rove:ok (join-memo-entry-p (funcall probe #(1)))))))

(rove:deftest join-memo-reconstructs-owned-uuid-columns
    (let* ((*backend* nil) (*query-work-memory-bytes* 65536)
                           (bytes (make-array 16 :element-type '(unsigned-byte 8) :initial-element 7))
                           (key (sql-uuid-from-octets bytes))
                           (inner (sql-uuid-from-octets bytes))
                           (probe-key (sql-uuid-from-octets bytes)))
      (multiple-value-bind (probe remember complete) (make-join-memo-probe 0 :direct)
        (dotimes (i 2)
          (rove:ok (null (funcall probe (vector key))))
          (funcall remember (vector i inner) nil #(1))
          (funcall complete))
        (fill bytes 9)
        (sql-uuid-from-octets bytes 0 key)
        (sql-uuid-from-octets bytes 0 inner)
        (let* ((entry (funcall probe (vector probe-key)))
               (row (first (join-memo-entry-rows entry)))
               (writable (replay-join-memo-row row probe-key entry nil)))
          (rove:ok (equalp writable (vector 1 probe-key)))
          (rove:ok (eq probe-key (aref (replay-join-memo-row row probe-key entry t) 1)))
          (sql-uuid-from-octets bytes 0 (aref writable 1))
          (rove:ok (not (join-memo-key-equal probe-key (aref writable 1))))
          (rove:ok (eq entry (funcall probe (vector probe-key))))
          (rove:ok (equalp (vector 1 probe-key) (replay-join-memo-row row probe-key entry nil)))
          ;; Extra UUIDs would retain a mutable object from the input.
          (rove:ok (null (join-memo-row-size (vector inner) probe-key)))
          (rove:ok (null (join-memo-row-size (vector probe-key probe-key) probe-key)))))))

(rove:deftest indexed-join-memo-owns-repeated-uuid-keys
    (let* ((*backend* nil) (*query-work-memory-bytes* 65536)
                           (bytes (make-array 16 :element-type '(unsigned-byte 8) :initial-element 7))
                           (key (sql-uuid-from-octets bytes))
                           (equal-key (sql-uuid-from-octets bytes)))
      (multiple-value-bind (probe remember complete) (make-join-memo-probe 0 :direct)
        (rove:ok (null (funcall probe (vector key))))
        (funcall remember #(1) nil #(1))
        (funcall complete)
        (rove:ok (null (funcall probe (vector key))))
        (funcall remember #(2) nil #(1))
        (funcall complete)
        (sql-uuid-from-octets (fill bytes 9) 0 key)
        (let ((hit (funcall probe (vector equal-key))))
          (rove:ok (and hit (equalp (join-memo-entry-rows hit) '(#(2))))))
        (rove:ok (null (funcall probe (vector key)))))))

(rove:deftest nested-loop-replays-owned-results
    (unit-check-property 'nested-loop-replay-keeps-inner-values-private))

(rove:deftest scalar-join-borrows-only-retained-replay-values
    (let* ((*backend* nil)
           (*datum-origin-capture* nil)
           (*query-work-memory-bytes* (* 4 1024 1024))
           (source (copy-seq "east"))
           (join '(:type :inner :qual (:bool t) :left-width 1 :right-width 1)))
      (dolist (reuse '(nil t))
        (with-query-temp-files ()
                               (let* ((left (list #(1) #(2)))
                                      (right (list (vector source)))
                                      (iterator (make-nested-loop-iterator
                                                 join
                                                 (make-sql-iterator (lambda () (when left (values (pop left) t))))
                                                 (make-sql-iterator (lambda () (when right (values (pop right) t))))
                                                 nil nil reuse)))
                                 (unwind-protect
                                      (let ((value (svref (sql-iterator-next iterator) 1)))
                                        (rove:ok (not (eq value source)))
                                        (unless reuse (setf (char value 0) #\W))
                                        (let ((next (sql-iterator-next iterator)))
                                          (rove:ok (equalp next #(2 "east")))
                                          (rove:ok (eq reuse (eq value (svref next 1))))))
                                   (close-sql-iterator iterator))))))
  (rove:ok (eq :copy-slots (nth-value 1 (bind-select-join-pair '(:qual (:bool nil)) t)))))

(rove:deftest scalar-join-retains-text-through-spill
    (let* ((*backend* nil)
           (*datum-origin-capture* nil)
           (*query-work-memory-bytes* 4096)
           (*query-temp-directory* (uiop:temporary-directory))
           (source (copy-seq "alpha"))
           (left (list #(1) #(2)))
           (join '(:type :inner :left-width 1 :right-width 2
                   :qual (:binop "=" (:col 1 :type :int4) (:col 2 :type :int8) :type :bool)))
           (step 0))
      (with-query-temp-files ()
                             (let* ((outer (make-sql-iterator (lambda () (when left (values (pop left) t)))))
                                    (inner (make-sql-iterator
                                            (lambda ()
                                              (case (incf step)
                                                (1 (values (vector 1 source) t))
                                                (2 (fill source #\z)
                                                 (values (vector 3 (make-string 8192 :initial-element #\x)) t))
                                                (3 (values #(2 "beta") t))))))
                                    (aggregate (make-sorted-aggregate-iterator
                                                (make-nested-loop-iterator join outer inner nil nil t) nil
                                                '((:kind :min :input (:col 3 :type :text) :type :text)
                                                  (:kind :max :input (:col 3 :type :text) :type :text)
                                                  (:kind :count :type :int8)))))
                               (unwind-protect
                                    (rove:ok (equalp (sql-iterator-next aggregate) #("alpha" "beta" 2)))
                                 (close-sql-iterator aggregate))))))

(rove:deftest count-join-switches-to-page-multiplicities-after-rewind
    (let* ((*backend* nil)
           (*query-work-memory-bytes* (* 4 1024 1024))
           (*current-snapshot* (make-snapshot-struct :xmin 3 :xmax 10 :xip nil :curcid 1))
           (columns (vector (make-pg-column :attnum 1 :type :int4)
                            (make-pg-column :attnum 2 :type :int8)))
           (relation (list :table (make-pg-class :columns columns)))
           (probe (make-count-join-probe :slot 1))
           (join '(:type :inner :left-width 2 :right-width 1
                   :qual (:binop "=" (:col 2 :type :int8) (:col 3 :type :int4) :type :bool)))
           (right (list #(3) #(3) (vector +null+) #(4)))
           (empty (page-init (make-page)))
           (mixed (page-init (make-page)))
           (left (list #(7 4) empty mixed)))
      (page-add-item empty (form-heap-tuple #(1 3) columns +frozen-xid+ 0 0 0 0))
      (dolist (row (list #(8 3) #(9 3) #(7 4) #(8 5) (vector 8 +null+) (vector +null+ 4)))
        (page-add-item mixed (form-heap-tuple row columns +frozen-xid+ 0 0 0 0)))
      (page-add-item mixed (form-heap-tuple #(7 4) columns 100 0 0 0 0))
      (multiple-value-bind (test slot accept span)
          (make-scalar-column-comparison-filter
           '(:binop ">=" (:col 1 :type :int4) (:const 7 :type :int4) :type :bool) t)
        (let ((counter (make-join-page-counter relation probe test slot accept span)))
          (rove:ok (null (funcall counter mixed)))
          (with-query-temp-files ()
                                 (let ((iterator
                                         (make-nested-loop-iterator
                                          join
                                          (make-sql-iterator
                                           (lambda ()
                                             (when left
                                               (let ((item (pop left)))
                                                 (values (if (simple-vector-p item) item (funcall counter item)) t)))))
                                          (make-sql-iterator (lambda () (when right (values (pop right) t))))
                                          nil t nil probe)))
                                   (unwind-protect
                                        (progn
                                          (rove:ok (equalp #() (sql-iterator-next iterator)))
                                          (rove:ok (eql 0 (sql-iterator-next iterator)))
                                          (rove:ok (eql 5 (sql-iterator-next iterator)))
                                          (rove:ok (not (nth-value 1 (sql-iterator-next iterator)))))
                                     (close-sql-iterator iterator))
                                   (rove:ok (null (count-join-probe-counts probe)))))))))

(rove:deftest nested-loop-polls-between-rejected-replay-rows
    (let* ((*backend* nil)
           (*query-work-memory-bytes* (* 4 1024 1024))
           (metadata (make-plan-node-metadata))
           (owner sb-thread:*current-thread*)
           (original (symbol-function 'check-for-interrupts))
           (left (list #(0) #(10)))
           (right (list #(1) #(2) #(3)))
           (join '(:type :inner :left-width 1 :right-width 1
                   :qual (:binop "<" (:col 1 :type :int4) (:col 2 :type :int4) :type :bool))))
      (with-query-temp-files ()
                             (let ((iterator
                                     (make-nested-loop-iterator
                                      join
                                      (make-sql-iterator (lambda () (when left (values (pop left) t))))
                                      (make-sql-iterator (lambda () (when right (values (pop right) t))))
                                      metadata nil t)))
                               (unwind-protect
                                    (let ((first (sql-iterator-next iterator)))
                                      (rove:ok (equalp first #(0 1)))
                                      (let ((second (sql-iterator-next iterator)))
                                        (rove:ok (eq first second))
                                        (rove:ok (equalp second #(0 2))))
                                      (rove:ok (equalp (sql-iterator-next iterator) #(0 3)))
                                      (setf (symbol-function 'check-for-interrupts)
                                            (lambda ()
                                              (when (and (eq sb-thread:*current-thread* owner)
                                                         (plusp (plan-node-metadata-filtered-row-count metadata)))
                                                (ereport "57014" "cancel during inner replay"))
                                              (funcall original)))
                                      (rove:ok (handler-case (progn (sql-iterator-next iterator) nil)
                                                 (pg-error (condition) (equal (pg-error-sqlstate condition) "57014"))))
                                      (rove:ok (= 1 (plan-node-metadata-filtered-row-count metadata))))
                                 (setf (symbol-function 'check-for-interrupts) original)
                                 (close-sql-iterator iterator))))))

(cl-spec:defproperty comparison-cost-follows-reordered-inputs
    ((left (range integer 1 32)) (right (range integer 1 32)))
  (:about join-inequality-cost-units)
  (:trials (:normal 64))
  (let ((join (list :left-width left :right-width right :reordered t :right-offset 0)))
    (flet ((cost (a b)
             (join-inequality-cost-units
              join (list :binop "<" (list :binop "+" (list :col a) '(:const 1)) (list :col b)))))
      (and (eql 2 (cost right (1+ right)))
           (eql 2 (cost (+ left right) 1))
           (null (cost 1 right))
           (null (cost (1+ right) (+ left right)))
           (null (cost 1 (1+ (+ left right))))))))

(cl-spec:defproperty computed-join-comparisons-keep-column-statistics
    ((left (range integer 1 32)) (right (range integer 1 32)) (layout (range integer 0 1)))
  (:about join-equality-filter-estimates)
  (:trials (:normal 32))
  (let* ((start (if (zerop layout) 0 left))
         (join (list :left-width left :right-width right :reordered t :right-offset start))
         (a (list :col (if (zerop start) (+ left right) left) :type :int4))
         (b (list :col (+ start right) :type :int4)))
    (flet ((check (bare input offsets)
             (let ((computed (list :binop "+" input '(:const 1 :type :int4) :type :int4)))
               (loop for op in '("=" "<>") for expected in '(0.25d0 0.75d0)
                     always (loop for args in (list (list bare computed) (list computed bare))
                                  always (multiple-value-bind (fraction cost)
                                             (join-equality-filter-estimates
                                              join (list* :binop op args)
                                              (lambda (pairs) (when (equal pairs (list offsets)) 0.25d0)))
                                           (and (eql fraction expected) (= cost 2))))))))
      (and (check a b (cons (1- (second a)) nil))
           (check b a (cons nil (1- right)))))))

(rove:deftest computed-equality-requires-separate-inputs
    (unit-check-property 'computed-join-comparisons-keep-column-statistics)
  (let ((a '(:col 1 :type :int4)) (b '(:col 2 :type :int4)))
    (dolist (right (list a '(:const 1 :type :int4)
                         (list :binop "+" a b :type :int4)
                         '(:col 3 :type :int4)))
      (rove:ng (join-equality-filter-estimates
                '(:left-width 1 :right-width 1) (list :binop "<>" a right)
                (lambda (pairs) (error "unexpected statistics request for ~a" pairs)))))))

(rove:deftest join-disjunction-needs-two-estimable-branches
    (let ((join '(:left-width 1 :right-width 1))
          (comparison '(:binop "<" (:col 1) (:col 2)))
          (routine '(:func "predicate" nil :routine-oid 42)))
      (let ((mixed (list :or comparison routine)))
        (multiple-value-bind (fraction units) (explain-boolean-qual-estimates mixed join)
          (rove:ok (< (abs (- fraction (/ 5.0d0 9))) 1.0d-12))
          (rove:ok (eql units 1)))
        (rove:ok (null (explain-boolean-qual-estimates mixed))))
      (dolist (term (list '(:binop "<" (:col 1) (:const 7)) (list :not comparison)))
        (rove:ok (null (explain-boolean-qual-estimates (list :or comparison term) join)))
        (rove:ok (null (explain-boolean-qual-estimates (list :or term comparison) join))))))

(cl-spec:defproperty negated-join-comparisons-preserve-three-values
    ((a (range integer -32000 32000)) (b (range integer -32000 32000)))
  (:about normalize-join-negations)
  (:trials (:normal 24))
  (loop for op in '("=" "<>" "<" "<=" ">" ">=")
        for test = (list :binop op '(:col 1 :type :int2) '(:col 2 :type :int8) :type :bool)
        always
        (loop for connective in '(:and :or)
              for other = '(:binop "<" (:col 3 :type :int4) (:col 2 :type :int8) :type :bool)
              for original = (list :not (list connective test (list :not other :type :bool) :type :bool)
                                   :type :bool)
              for normalized = (normalize-join-negations original)
              always (and (eq (first normalized) (if (eq connective :and) :or :and))
                          (eq (normalize-join-negations normalized) normalized)
                          (loop for row in (list (vector a b 0) (vector b a 0) (vector a a 0)
                                                 (vector +null+ b 0) (vector a +null+ 0) (vector a b +null+))
                                always (eq (eval-expr original row) (eval-expr normalized row)))))))

(rove:deftest negated-join-comparisons
    (unit-check-property 'negated-join-comparisons-preserve-three-values)
  (let* ((qual '(:not (:or (:binop "<" (:col 1 :type :int4) (:col 2 :type :int4) :type :bool)
                       (:binop ">" (:binop "+" (:col 3 :type :int4) (:const 1 :type :int4) :type :int4)
                        (:const 0 :type :int4) :type :bool) :type :bool) :type :bool))
         (test (bind-integer-row-comparison (normalize-join-negations qual))))
    (rove:ng (funcall test (vector 1 2 +int4-max+)))
    (rove:ok (handler-case (progn (funcall test (vector +null+ 2 +int4-max+)) nil)
               (pg-error (condition) (equal (pg-error-sqlstate condition) "22003")))))
  ;; Failure on the second operand must discard the first rewrite.
  (let ((qual '(:not (:or (:binop "=" (:col 1 :type :int4) (:col 2 :type :int4) :type :bool)
                      (:binop "@>" (:col 3 :type :aclitem-array) (:col 4 :type :aclitem) :type :bool)
                      :type :bool) :type :bool)))
    (rove:ok (eq qual (normalize-join-negations qual)))))

(rove:deftest join-disjunction-keeps-unknown-and-skips-unreachable-errors
    (let ((test (bind-integer-row-comparison
                 '(:or (:binop "<" (:col 1 :type :int4) (:col 2 :type :int4) :type :bool)
                   (:binop ">" (:binop "+" (:col 3 :type :int4) (:const 1 :type :int4) :type :int4)
                    (:const 0 :type :int4) :type :bool) :type :bool))))
      (rove:ok (funcall test (vector 1 2 +int4-max+)))
      (rove:ok (funcall test (vector +null+ 2 0)))
      (rove:ok (null (funcall test (vector +null+ 2 -1))))
      (rove:ok (handler-case (progn (funcall test (vector +null+ 2 +int4-max+)) nil)
                 (pg-error (condition) (equal (pg-error-sqlstate condition) "22003"))))))

(rove:deftest join-comparisons-preserve-unknown-and-short-circuit
    (unit-check-property 'comparison-cost-follows-reordered-inputs)
  (let ((test (bind-integer-row-comparison
               '(:and (:binop "<" (:col 1 :type :int4) (:col 2 :type :int8) :type :bool)
                 (:binop ">" (:binop "+" (:col 3 :type :int4) (:const 1 :type :int4) :type :int4)
                  (:col 2 :type :int8) :type :bool) :type :bool))))
    (rove:ok (funcall test #(1 2 2)))
    (rove:ok (null (funcall test (vector 3 2 +int4-max+))))
    (rove:ok (null (funcall test (vector +null+ 2 2))))
    (rove:ok (handler-case (progn (funcall test (vector +null+ 2 +int4-max+)) nil)
               (pg-error (condition) (equal (pg-error-sqlstate condition) "22003"))))))

(rove:deftest bound-join-comparison-reads-current-parameters
    (let ((qualify (bind-select-join-pair
                    '(:qual (:binop "<" (:binop "+" (:col 1 :type :int4)
                                         (:parameter 1 :type :int4) :type :int4)
                             (:col 2 :type :int8) :type :bool)))))
      (flet ((match (parameter)
               (let ((*query-parameter-values* (vector parameter)))
                 (funcall qualify #(7) #(10) nil nil nil nil))))
        (rove:ok (equalp #(7 10) (match 2)))
        (rove:ok (null (match 3)))
        (rove:ok (null (match +null+)))
        (rove:ok (handler-case (progn (match +int4-max+) nil)
                   (pg-error (condition) (string= "22003" (pg-error-sqlstate condition))))))))

(rove:deftest integer-column-filter-rejects-null-operands
    (let ((accept (make-scalar-column-comparison-filter
                   '(:binop "<" (:col 1 :type :int2) (:col 2 :type :int8) :type :bool))))
      (rove:ok (funcall accept #(-1 4294967296)))
      (rove:ok (not (funcall accept #(2 2))))
      (rove:ok (not (funcall accept (vector +null+ 2))))
      (rove:ok (not (funcall accept (vector 1 +null+)))))
  (rove:ok (null (make-scalar-column-comparison-filter
                  '(:binop "<" (:col 1 :type :text) (:col 2 :type :text) :type :bool)))))

(rove:deftest count-only-join-rewinds-spilled-inner-rows
    (let ((*backend* nil)
          (*query-temp-directory* (uiop:temporary-directory))
          (*query-work-memory-bytes* 1)
          (join '(:type :inner :left-width 1 :right-width 1
                  :qual (:binop "=" (:col 1 :type :int4) (:col 2 :type :int8)))))
      (with-query-temp-files ()
                             (flet ((input (keys)
                                      (make-sql-iterator
                                       (lambda () (when keys (values (vector (pop keys)) t))))))
                               (let ((iterator (make-nested-loop-iterator
                                                join (input '(1 2 2 3)) (input '(2 2 1)) nil t)))
                                 (unwind-protect
                                      (let ((rows (loop for (row present) = (multiple-value-list (sql-iterator-next iterator))
                                                        while present collect row)))
                                        ;; The spilled reader must still return one token per match.
                                        (rove:ok (equalp rows '(#() #() #() #() #()))))
                                   (close-sql-iterator iterator)))))))

(rove:deftest sealed-compact-replay-rewinds-the-same-reader
    (let ((*query-temp-directory* (uiop:temporary-directory))
          (rows '(#(1) #(2) #(3))))
      (with-query-temp-files ()
                             (let* ((producer (make-sql-iterator (lambda () (when rows (values (pop rows) t)))))
                                    (store (make-query-replay-store producer 1 nil t)))
                               (unwind-protect
                                    (multiple-value-bind (reader rewind) (make-query-replay-reader store :rewind-p t)
                                      (rove:ok (not (funcall rewind)))
                                      (loop for index from 1 to 3
                                            do (rove:ok (equalp (vector index) (sql-iterator-next reader))))
                                      (rove:ok (not (nth-value 1 (sql-iterator-next reader))))
                                      (rove:ok (query-row-spool-pathname (query-replay-store-spool store)))
                                      (rove:ok (funcall rewind))
                                      (rove:ok (equalp #(1) (sql-iterator-next reader)))
                                      ;; Discard read-ahead even when rewinding a partially read block.
                                      (rove:ok (funcall rewind))
                                      (rove:ok (equalp #(1) (sql-iterator-next reader))))
                                 (close-query-replay-store store))))))

(rove:deftest sequential-replay-selects-one-format-at-spill
    (let* ((*query-temp-directory* (uiop:temporary-directory))
           (wide (vector (make-string (1+ +query-sort-spill-buffer-size+) :initial-element #\東))))
      (dolist (first (list wide #(1)))
        (with-query-temp-files ()
                               (let* ((rows (list first wide #(3)))
                                      (remaining rows)
                                      (input (make-sql-iterator
                                              (lambda () (when remaining (values (pop remaining) t)))))
                                      (store (make-query-replay-store input +query-sort-spill-buffer-size+ nil t))
                                      (spool (query-replay-store-spool store)))
                                 (unwind-protect
                                      (multiple-value-bind (reader rewind) (make-query-replay-reader store :rewind-p t)
                                        (loop for pass below 2
                                              do (dolist (expected rows)
                                                   (rove:ok (equalp expected (sql-iterator-next reader)))
                                                   (when (and (zerop pass) (eq expected first) (not (eq first wide)))
                                                     (rove:ok (null (query-row-spool-pathname spool)))))
                                                 (rove:ok (not (nth-value 1 (sql-iterator-next reader))))
                                                 (rove:ok (query-row-spool-pathname spool))
                                                 (rove:ok (eq (not (eq first wide)) (query-row-spool-compact-p spool)))
                                                 (rove:ok (funcall rewind))))
                                   (close-query-replay-store store)))))))

(rove:deftest sequential-replay-expands-for-wide-utf8
    (let* ((*query-temp-directory* (uiop:temporary-directory))
           (wide (vector (make-string 4097 :initial-element #\東)))
           (oversized (vector (make-string 16384 :initial-element #\a)))
           (rows (list wide wide wide wide #(1) oversized wide)))
      (with-query-temp-files ()
                             (let* ((remaining rows)
                                    (producer (make-sql-iterator
                                               (lambda () (when remaining (values (pop remaining) t)))))
                                    (store (make-query-replay-store producer 65536 nil t))
                                    (spool (query-replay-store-spool store)))
                               (unwind-protect
                                    (multiple-value-bind (reader rewind) (make-query-replay-reader store :rewind-p t)
                                      (loop repeat 2
                                            do (dolist (row rows)
                                                 (rove:ok (equalp row (sql-iterator-next reader))))
                                               (rove:ok (not (nth-value 1 (sql-iterator-next reader))))
                                               (rove:ok (query-row-spool-pathname spool))
                                               (rove:ok (query-row-spool-compact-p spool))
                                               (rove:ok (= 16384 (query-row-spool-compact-buffer-size spool)))
                                               (rove:ok (funcall rewind))))
                                 (close-query-replay-store store))))))

(rove:deftest sequential-replay-sizes-buffer-for-retained-rows
    (let ((*query-temp-directory* (uiop:temporary-directory))
          (*datum-origin-capture* nil))
      (dolist (width '(1 4097))
        (with-query-temp-files ()
                               (let* ((store (make-query-replay-store nil 65536 nil t))
                                      (spool (query-replay-store-spool store))
                                      (first (vector (make-string width :initial-element #\東))))
                                 (unwind-protect
                                      (progn
                                        (append-query-replay-row store first)
                                        (rove:ok (null (query-row-spool-pathname spool)))
                                        (loop repeat 1000 until (query-row-spool-pathname spool)
                                              do (append-query-replay-row store #(42)))
                                        (rove:ok (query-row-spool-pathname spool))
                                        (rove:ok (= (if (= width 1) +query-sort-spill-buffer-size+ 16384)
                                                    (query-row-spool-compact-buffer-size spool)))
                                        (rove:ok (query-row-spool-compact-p spool))
                                        (query-row-spool-seal spool)
                                        ;; A text escape would still round-trip but defeat the larger buffer.
                                        (let ((input (open-query-temp-input (query-row-spool-pathname spool) t)))
                                          (unwind-protect
                                               (rove:ok (/= #xff (read-byte input)))
                                            (finish-query-temp-stream input nil)))
                                        (let ((reader (make-query-replay-reader store)))
                                          (rove:ok (equalp first (sql-iterator-next reader)))
                                          (rove:ok (equalp #(42) (sql-iterator-next reader)))))
                                   (close-query-replay-store store)))))))

(cl-spec:defproperty slot-projection-borrowed-and-owned-results
    ((a (range integer 1 4)) (b (range integer 1 4)))
  (:about bind-slot-projection)
  (:trials (:normal 64))
  (let* ((targets (mapcar (lambda (n) (list :expr (list :col n))) (list a b a)))
         (destination (make-array 3))
         (borrow (bind-slot-projection targets :destination destination))
         (own (bind-slot-projection targets :retain-input-p t))
         (row (vector 1 "two" +null+ 4))
         (next (vector +null+ 3 2 1))
         (saved (funcall own row nil))
         (expected (make-select-result-row row nil targets)))
    (and (eq (cdr saved) row)
         (eq destination (funcall borrow row nil))
         (equalp destination (car expected))
         (eq destination (funcall borrow next nil))
         (equalp destination (car (make-select-result-row next nil targets)))
         (equalp (funcall own next nil) (make-select-result-row next nil targets))
         (equalp saved expected))))

(rove:deftest slot-projection-respects-destination-lifetime
    (unit-check-property 'slot-projection-borrowed-and-owned-results))

(cl-spec:defproperty projected-hash-capacity-and-key-words
    ((blocks (range integer 0 32)) (key (range integer -9223372036854775808 9223372036854775807)))
  (:about projected-hash-slot-count)
  (:trials (:normal 256))
  (let* ((slots (projected-hash-slot-count blocks))
         (capacity (* blocks (floor (- +blcksz+ +size-of-page-header+)
                                    (+ +size-of-item-id+ +size-of-heap-tuple-header+))))
         (low (signed-hash-low-word key)))
    (and (typep low '(signed-byte 32))
         (= key (logior (ldb (byte 32 0) low) (ash (ash key -32) 32)))
         (if slots
             (and (= 1 (logcount slots)) (<= slots +int4-hash-slot-count+)
                  (<= (* 3 capacity) (* 2 slots)))
             (> capacity +int4-hash-load-limit+)))))

(cl-spec:defproperty resident-hash-capacity-bounds-physical-keys
    ((blocks (range integer 0 32)) (power (range integer 2 4)))
  (:about fixed-hash-counter)
  (:trials (:normal 128))
  (let* ((width (ash 1 power))
         (tuple-bytes (maxalign (+ (maxalign +size-of-heap-tuple-header+) width)))
         (rows (* blocks (floor (- +blcksz+ +size-of-page-header+)
                                (+ +size-of-item-id+ tuple-bytes))))
         (resident (fixed-hash-counter blocks width nil)))
    (if resident
        (and (<= rows +int4-hash-load-limit+)
             (eq resident (fixed-hash-counter blocks width t)))
        (and (> blocks 1) (fixed-hash-counter blocks width t) t))))

(cl-spec:defproperty resident-hash-prices-cached-descents
    ((rows (range integer 820 900)))
  (:about resident-key-hash-path)
  (:trials (:normal 12))
  (labels ((relation (n groups correlation)
             (make-pg-class
              :columns (vector (make-pg-column :attnum 1 :type :uuid))
              :statistics (make-pg-table-statistics
                           :row-count n :sample-count n
                           :columns (vector (make-pg-column-statistics
                                             :null-fraction 0d0 :distinct-count groups :correlation correlation)))))
           (choice (groups correlation &optional (budget 65536) origins)
             (let ((*query-work-memory-bytes* budget)
                   (*datum-origin-capture* origins))
               (resident-key-hash-path (relation rows groups correlation)
                                       (relation 5000 5000 1d0) :uuid 1))))
    (and (loop for corr in '(-1d0 0d0 1d0)
               always (multiple-value-bind (path bypass) (choice rows corr)
                        (and path (plusp (select-scan-path-hash-build-bytes path))
                             (eq bypass (zerop corr)))))
         (not (choice 4 0d0))
         (not (choice rows nil))
         (not (choice rows 0d0 4096))
         (not (choice rows 0d0 65536 t)))))

(rove:deftest resident-key-lookup-costs
    (unit-check-property 'resident-hash-prices-cached-descents))

(rove:deftest fixed-hash-count-admission
    (unit-check-property 'resident-hash-capacity-bounds-physical-keys)
  (unit-check-property 'projected-hash-capacity-and-key-words)
  (dolist (width '(4 8 16))
    (rove:ok (fixed-hash-counter 1 width nil))
    (rove:ok (null (fixed-hash-counter 32 width nil)))))

(rove:deftest hash-count-prunes-only-pure-equality-inputs
    ;; The two equality keys occupy different slots. Swapping the build side
    ;; must swap key demand too, even under EXPLAIN ANALYZE.
    (let* ((relations (loop for oid in '(41 42)
                            collect (list :table (make-pg-class :oid oid))))
           (left '(:seq-scan 0 41))
           (right '(:seq-scan 1 42))
           (original (symbol-function 'make-sequential-select-scan-iterator))
           (requests nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'make-sequential-select-scan-iterator)
                   (lambda (node relations relation &key ephemeral-slot &allow-other-keys)
                     (declare (ignore relations relation))
                     (push (cons node ephemeral-slot) requests)
                     (let ((rows (if (eq node left) (list #(3 1) #(7 2)) (list #(1 4) #(1 2)))))
                       (make-sql-iterator (lambda () (when rows (values (pop rows) t)))))))
             (dolist (build-left-p '(nil t))
               (dolist (residual '(nil (:binop "<" (:col 1 :type :int4) (:col 4 :type :int4))))
                 (let* ((join (list :type :inner :left-width 2 :right-width 2 :build-left-p build-left-p
                                    :hash-keys '(#(1) #(0) #(:int4)) :hash-residual residual))
                        (node (list :hash-join join left right))
                        (*query-plan-instrumentation-p* :rows)
                        (*cte-active-plan* (%make-query-plan :physical node))
                        (metadata (query-plan-metadata *cte-active-plan*))
                        (expected (if residual 1 2)))
                   (setf requests nil)
                   (dolist (part (list node left right))
                     (setf (gethash part metadata) (make-plan-node-metadata)))
                   (let ((count (make-ungrouped-count-iterator (make-count-input-iterator node relations) 1)))
                     (unwind-protect
                          (rove:ok (equalp (sql-iterator-next count) (vector expected)))
                       (close-sql-iterator count)))
                   (rove:ok (equal (assoc left requests) (cons left (unless residual 1))))
                   (rove:ok (equal (assoc right requests) (cons right (unless residual 0))))
                   (dolist (part (list node left right))
                     (rove:ok (= (if (eq part node) expected 2)
                                 (plan-node-metadata-actual-row-count (gethash part metadata)))))))))
        (setf (symbol-function 'make-sequential-select-scan-iterator) original))))

(cl-spec:defproperty cross-sum-agrees-with-row-arithmetic
    ((a (range integer -120 120)) (b (range integer -120 120))
                                  (op (member "+" "-" "*")) (type (member :int2 :int4 :int8))
                                  (reordered (member nil t)))
  (:about bind-cross-sum)
  (:trials (:normal 96))
  (let* ((join (list :left-width 1 :right-width 1 :reordered reordered :right-offset 0))
         (input (list :binop op (list :col 1 :type type) (list :col 2 :type type) :type type))
         (reader (bind-cross-sum join input))
         (state (make-sum-transition :type (if (eq type :int8) :numeric :int8)))
         (rows (vector (vector a) (vector +null+) (vector 3)))
         (fn (sql-integer-arithmetic-operator op)))
    (flet ((expected (x y) (if reordered (funcall fn x y) (funcall fn y x))))
      (and reader
           (loop for y in (list b +null+ (- b))
                 ;; Reordered base scans place values in the full query row.
                 for row = (if reordered (vector +null+ y) (vector y))
                 always (multiple-value-bind (sum safe) (funcall reader row rows state)
                          (and safe (eql sum (if (eq y +null+) +null+ (+ (expected a y) (expected 3 y)))))))))))

(cl-spec:defproperty hash-count-matches-full-join-rows
    ((n (range integer 5 24)) (swap (member nil t)) (reverse-p (member nil t))
                              (op (member "<" ">" "<=" ">=" "=" "<>")) (budget (member 512 65536)))
  (:about bind-hash-count-comparison make-hash-join-iterator)
  (:trials (:normal 64))
  (let* ((*query-temp-directory* (uiop:temporary-directory))
         (a '(:col 2 :type :int2)) (b '(:col 3 :type :int8))
         (qual (list :binop op (if reverse-p b a) (if reverse-p a b) :type :bool))
         (test (bind-hash-count-comparison qual 2 2))
         (left (loop for i below n collect (vector (mod i 4) (if (oddp i) i +null+))))
         (right (loop for i from 1 to n collect (vector (if (= i 4) +null+ (- n i)) (mod i 5)))))
    (labels ((input (rows)
               (make-sql-iterator (lambda () (when rows (values (pop rows) t)))))
             (count-rows (markers)
               (let ((join (make-hash-join-iterator
                            (input (if swap right left)) (input (if swap left right))
                            (if swap #(1) #(0)) (if swap #(0) #(1)) #(:int4)
                            :build-left-p swap :memory-limit budget
                            :preserve-probe-width 2 :preserve-build-width 2
                            :output-row (when markers :count-only)
                            :residual (if markers test (bind-integer-row-comparison qual)))))
                 (unwind-protect
                      (loop for (row present) = (multiple-value-list (sql-iterator-next join))
                            while present sum (if markers row 1))
                   (close-sql-iterator join)))))
      (with-query-temp-files ()
                             (and test (= (count-rows t) (count-rows nil)))))))

(cl-spec:defproperty hash-pair-consumer-preserves-logical-sides
    ((n (range integer 4 25)) (swap (member nil t)) (budget (member 512 65536)) (estimate (member nil 2048)))
  (:about make-hash-join-iterator)
  (:trials (:normal 48))
  (let ((*query-temp-directory* (uiop:temporary-directory))
        (pairs nil) (expected nil))
    (flet ((input (rows)
             (make-sql-iterator (lambda () (when rows (values (pop rows) t)))))
           (consume (left right) (push (list (aref left 1) (aref right 1)) pairs)))
      (let ((left (input (loop for i below n collect (vector i i))))
            (right (input (loop for i from 1 to n append (list (vector i (- i)) (vector i (+ n i)))))))
        (push (list 0 +null+) expected)
        (loop for i from 1 to n for lhs = (if (= i n) +null+ i)
              do (push (list lhs (- i)) expected)
                 (push (list lhs (+ n i)) expected))
        (with-query-temp-files ()
                               (let ((join (make-hash-join-iterator
                                            (if swap right left) (if swap left right) #(0) #(0) #(:int4)
                                            :build-left-p swap :memory-limit budget :estimated-build-rows estimate :consume-pair #'consume
                                            :preserve-probe-width 2 :preserve-build-width 2)))
                                 (unwind-protect
                                      (and (not (nth-value 1 (sql-iterator-next join)))
                                           (= (length pairs) (length expected))
                                           (null (set-exclusive-or pairs expected :test #'equal)))
                                   (close-sql-iterator join))))))))

(cl-spec:defproperty heap-hash-probe-agrees-with-row
    ((n (range integer -32768 32767)) (offset (range integer 0 15))
                                      (type (member :int2 :int4 :int8 :uuid)))
  (:about make-heap-hash-page-predicate)
  (:trials (:normal 128))
  (let* ((columns (vector (make-pg-column :attnum 1 :type :int2)
                          (make-pg-column :attnum 2 :type type)
                          (make-pg-column :attnum 3 :type :int4)))
         (probe (make-hash-probe-key :slot 1))
         (layout (make-scan-fixed-layout columns nil nil probe))
         (destination (vector nil nil nil))
         (predicate (make-heap-hash-page-predicate columns layout probe destination))
         (uuid (make-array 16 :element-type '(unsigned-byte 8)))
         (key (case type
                (:uuid
                 (dotimes (i 16) (setf (aref uuid i) (logand 255 (+ n i))))
                 (sql-uuid-from-octets uuid))
                (:int8 (ash n 48))
                (otherwise n)))
         (row (vector 42 key 128))
         (tuple (form-heap-tuple row columns +frozen-xid+ 0 0 0 0))
         (end (+ offset (length tuple)))
         (page (make-array (+ end 7) :element-type '(unsigned-byte 8) :initial-element 255))
         (types (vector (if (eq type :uuid) :uuid :int8)))
         (hash (hash-join-row-hash row #(1) types))
         (table (make-hash-table :test #'eql))
         (chain (list (make-hash-join-row :values row))))
    (replace page tuple :start1 offset)
    (flet ((handled-p (mask) (nth-value 1 (funcall predicate page offset end mask))))
      (and (not (handled-p 0))
           (progn (publish-hash-build :probe probe table nil 0 nil) (handled-p 0))
           (not (handled-p +heap-hasnull+))
           (progn
             (setf (gethash hash table) chain)
             (multiple-value-bind (match handled decoded) (funcall predicate page offset end 0)
               (if (eq type :uuid)
                   (not (or handled decoded))
                   (and handled match (eq destination decoded) (equalp decoded row)))))
           (eq chain (hash-probe-key-chain probe))
           (eq chain (hash-probe-candidates table row #(1) types probe))
           (null (hash-probe-key-chain probe))
           (progn (clrhash table) (handled-p 0))))))

(rove:deftest heap-hash-hit-returns-the-decoded-scan-row
    (let* ((columns (vector (make-pg-column :attnum 1 :type :int8)
                            (make-pg-column :attnum 2 :type :int4)))
           (page (page-init (make-page)))
           (snapshot (make-snapshot-struct :xmin 3 :xmax 10 :xip nil :curcid 1))
           (probe (make-hash-probe-key :slot 0))
           (layout (make-scan-fixed-layout columns nil nil probe))
           (destination (vector nil nil))
           (predicate (make-heap-hash-page-predicate columns layout probe destination))
           (row (vector (ash 1 62) 42))
           (table (make-hash-table :test #'eql)))
      (page-add-item page (form-heap-tuple row columns +frozen-xid+ 0 0 0 0))
      (setf (gethash (hash-join-row-hash row #(0) #(:int8)) table)
            (list (make-hash-join-row :values row)))
      (publish-hash-build :probe probe table nil 0 nil)
      (let ((reader (make-visible-heap-page-reader page columns snapshot :fixed layout nil nil nil predicate)))
        (multiple-value-bind (result present) (funcall reader)
          (rove:ok present)
          (rove:ok (eq result destination))
          (rove:ok (equalp result row)))
        (rove:ok (not (nth-value 1 (funcall reader)))))))

(rove:deftest empty-hash-build-skips-unneeded-probe-keys
    (let* ((rows (list #(0)))
           (probe (make-sql-iterator (lambda () (when rows (values (pop rows) t)))))
           (build (make-sql-iterator (lambda () (values))))
           (join (make-hash-join-iterator probe build (vector (lambda (row) (/ 1 (aref row 0))))
                                          #(0) #(:int4))))
      (unwind-protect
           (progn
             (rove:ok (not (nth-value 1 (sql-iterator-next join))))
             (rove:ok rows))
        (close-sql-iterator join))))

(rove:deftest heap-hash-rejects-only-definite-misses
    (unit-check-property 'heap-hash-probe-agrees-with-row)
  (let* ((probe (make-hash-probe-key :slot 0))
         (rows (list #(1) #(2)))
         (build (list #(2)))
         (join (make-hash-join-iterator
                (make-sql-iterator
                 (lambda ()
                   (when rows
                     ;; Force a collision. A bucket hit must still recheck equality.
                     (setf (hash-probe-key-chain probe)
                           (hash-join-chain (hash-probe-key-table probe)
                                            (hash-join-row-hash #(2) #(0) #(:int4))))
                     (values (pop rows) t))))
                (make-sql-iterator (lambda () (when build (values (pop build) t))))
                #(0) #(0) #(:int4) :probe-key probe)))
    (unwind-protect
         (progn
           (rove:ok (equalp (sql-iterator-next join) #(2 2)))
           (rove:ok (hash-probe-key-table probe))
           (rove:ok (not (nth-value 1 (sql-iterator-next join)))))
      (close-sql-iterator join))
    (rove:ok (null (hash-probe-key-table probe)))))

(rove:deftest spilled-hash-build-does-not-filter-the-probe-scan
    (let ((*query-temp-directory* (uiop:temporary-directory))
          (probe (make-hash-probe-key :slot 0))
          (stats (make-hash-join-stats))
          (seen nil))
      (with-query-temp-files ()
                             (flet ((input (probing)
                                      (let ((n 0))
                                        (make-sql-iterator
                                         (lambda ()
                                           (when probing (assert (null (hash-probe-key-table probe))))
                                           (when (< n 40) (values (vector (incf n)) t)))))))
                               (let ((join (make-hash-join-iterator (input t) (input nil) #(0) #(0) #(:int4)
                                                                    :probe-key probe :memory-limit 512 :stats stats)))
                                 (unwind-protect
                                      (map-sql-iterator join (lambda (row) (push (copy-seq row) seen)))
                                   (close-sql-iterator join)))))
      (rove:ok (plusp (hash-join-stats-spill-batches stats)))
      (rove:ok (equalp (sort seen #'< :key (lambda (row) (aref row 0)))
                       (loop for i from 1 to 40 collect (vector i i))))))

(rove:deftest cross-sum-requires-safe-intermediate-values
    (unit-check-property 'cross-sum-agrees-with-row-arithmetic)
  (let* ((join '(:left-width 1 :right-width 1))
         (input '(:binop "+" (:col 1 :type :int4) (:col 2 :type :int4) :type :int4))
         (state (make-sum-transition :type :int8))
         (rows #(#(1) #(-1))))
    (flet ((safe (outer)
             (nth-value 1 (funcall (bind-cross-sum join input) (vector outer) rows state))))
      (rove:ok (safe 0))
      (rove:ng (safe +int4-max+))
      ;; The first transition overflows even though the second cancels it.
      (setf (sum-transition-value state) +int8-max+)
      (rove:ng (safe 0)))))

(rove:deftest compact-hash-aggregate-rechecks-collisions
    (let ((table (bounded-hash-build 65536 8))
          (pairs nil))
      ;; Put unequal keys under the same hash, including a bucket with no match.
      (dolist (key '(4 7 4))
        (rove:ok (compact-hash-insert table 10 (vector key) nil nil 65536)))
      (flet ((consume (left right) (push (list (aref left 0) (aref right 0)) pairs)))
        (dolist (key '(3 4))
          (rove:ok (eq (= key 4)
                       (consume-compact-hash-chain table (compact-hash-chain table 10)
                                                   (vector key) #'equalp nil t #'consume)))))
      (rove:ok (equal pairs '((4 4) (4 4))))
      (rove:ok (equal (subseq (compact-hash-build-matched table) 1 4) #*101))))

(rove:deftest hash-pair-consumer-drains-full-join
    (unit-check-property 'hash-pair-consumer-preserves-logical-sides)
  (unit-check-property 'hash-count-matches-full-join-rows))

(rove:deftest hash-join-reuses-only-explicit-output-rows
    (flet ((input (&rest rows)
             ;; A heap scan can overwrite its slot on every pull, including EOF.
             (let ((slot (make-array (length (first rows)))))
               (make-sql-iterator
                (lambda ()
                  (fill slot +null+)
                  (when rows (values (replace slot (pop rows)) t)))))))
      (dolist (scratch (list nil (make-array 4)))
        (let ((join (make-hash-join-iterator
                     (input #(1 "a") #(2 "b")) (input #(1 "c") #(3 "d") #(1 "e"))
                     #(0) #(0) #(:int4) :output-row scratch
                     :preserve-probe-width 2 :preserve-build-width 2))
              (seen nil) (retained nil))
          (unwind-protect
               (map-sql-iterator
                join (lambda (row)
                       (push row seen)
                       (push (if scratch (copy-seq row) row) retained)))
            (close-sql-iterator join))
          (rove:ok (= (length seen) 4))
          (rove:ok (if scratch (every (lambda (row) (eq row scratch)) seen)
                       (= (length (remove-duplicates seen :test #'eq)) 4)))
          (rove:ok (null (set-exclusive-or retained
                                           (list #(1 "a" 1 "c") #(1 "a" 1 "e")
                                                 (vector 2 "b" +null+ +null+)
                                                 (vector +null+ +null+ 3 "d"))
                                           :test #'equalp)))))))

(rove:deftest hash-join-preserves-real-origins-and-presence-across-repartition
    (let ((*datum-origin-capture* t)
          (*query-temp-directory* (uiop:temporary-directory)))
      (flet ((input (source start)
               (let ((key start)
                     (presence (vector source)))
                 (make-sql-iterator
                  (lambda ()
                    (when (< key (+ start 40))
                      (let* ((item (prog1 key (incf key)))
                             (compression (make-heap-compressed-varlena :payload (vector source item)))
                             (origin (make-datum-origin :compressed compression)))
                        (values (vector item) t (vector origin) nil presence)))))))
             (payload (origin)
               (and origin (heap-compressed-varlena-payload (datum-origin-compressed origin)))))
        (dolist (build-left-p '(nil t))
          (dolist (budget '(512 65536))
            (with-query-temp-files
              (let* ((left (input 11 0))
                     (right (input 12 1))
                     (seen (make-array 41 :initial-element 0))
                     (stats (make-hash-join-stats))
                     (join (make-hash-join-iterator
                            (if build-left-p right left) (if build-left-p left right)
                            #(0) #(0) #(:int4) :build-left-p build-left-p
                            :preserve-probe-width 1 :preserve-build-width 1 :memory-limit budget :stats stats)))
                (unwind-protect
                     (map-sql-iterator
                      join
                      (lambda (row)
                        (let* ((lhs (aref row 0)) (rhs (aref row 1))
                                                  (key (if (eq lhs +null+) rhs lhs))
                                                  (left-p (< key 40))
                                                  (right-p (plusp key))
                                                  (origins *query-row-origins*))
                          (incf (aref seen key))
                          (rove:ok (eql lhs (if left-p key +null+)))
                          (rove:ok (eql rhs (if right-p key +null+)))
                          (rove:ok (equalp (payload (aref origins 0)) (when left-p (vector 11 key))))
                          (rove:ok (equalp (payload (aref origins 1)) (when right-p (vector 12 key))))
                          (rove:ok (equalp *query-row-presence*
                                           (cond ((and left-p right-p) #(11 12))
                                                 (left-p #(11)) (t #(12))))))))
                  (close-sql-iterator join))
                (rove:ok (every (lambda (count) (= count 1)) seen))
                (rove:ok (if (= budget 512)
                             (> (hash-join-stats-spill-batches stats) 8)
                             (zerop (hash-join-stats-spill-batches stats)))))))))))

(rove:deftest joins-preserve-source-presence-in-memory-and-on-disk
    (dolist (memory '(1 100000))
      (let ((*query-work-memory-bytes* memory)
            (*datum-origin-capture* t)
            (*query-temp-directory* (uiop:temporary-directory)))
        (dolist (type '(:inner :left :right :full))
          (dolist (match-p '(nil t))
            (with-query-temp-files ()
                                   (let ((join (list :type type :qual (list :bool match-p) :left-width 1 :right-width 1))
                                         (expected (if match-p (list #(11 12))
                                                       (case type
                                                         (:inner nil) (:left (list #(11)))
                                                         (:right (list #(12))) (:full (list #(11) #(12))))))
                                         (seen nil))
                                     (flet ((input (identity)
                                              (let ((pending t))
                                                (make-sql-iterator
                                                 (lambda ()
                                                   (when pending
                                                     (setf pending nil)
                                                     (values (vector +null+) t nil nil (vector identity))))))))
                                       (let ((iterator (make-nested-loop-iterator join (input 11) (input 12))))
                                         (unwind-protect
                                              (map-sql-iterator iterator
                                                                (lambda (row)
                                                                  (rove:ok (every (lambda (value) (eq value +null+)) row))
                                                                  (rove:ok (null *query-row-origins*))
                                                                  (push (copy-seq *query-row-presence*) seen)))
                                           (close-sql-iterator iterator))))
                                     (rove:ok (equalp (nreverse seen) expected)))))))))


(rove:deftest empty-left-join-streams-unmatched-right-without-spilling
    (dolist (type '(:right :full))
      (let ((*query-work-memory-bytes* 1)
            (*query-temp-file-limit-bytes* 0)
            (*datum-origin-capture* t)
            (origin (make-datum-origin :compressed (make-heap-compressed-varlena :payload #(1 2))))
            (*query-temp-directory* (uiop:temporary-directory))
            (join (list :type type :qual '(:bool nil) :left-width 1 :right-width 1))
            (right-next 0)
            (closed 0))

        (with-query-temp-files ()
                               (let* ((left (make-sql-iterator (lambda () (values nil nil))))
                                      (right (make-sql-iterator
                                              (lambda ()
                                                (incf right-next)
                                                (when (<= right-next 2)
                                                  (values (vector (+ 4 right-next)) t (vector origin) nil #(12))))
                                              (lambda () (incf closed))))
                                      (iterator (make-nested-loop-iterator join left right)))
                                 (unwind-protect
                                      (loop for expected in '(5 6)
                                            do (multiple-value-bind (row present origins toast presence)
                                                   (sql-iterator-next iterator)
                                                 (declare (ignore toast))
                                                 (rove:ok present)
                                                 (rove:ok (eq (aref row 0) +null+))
                                                 (rove:ok (= (aref row 1) expected))
                                                 (rove:ok (equalp presence #(12)))
                                                 (rove:ok (null (aref origins 0)))
                                                 (rove:ok (eq (aref origins 1) origin))
                                                 (rove:ok (= right-next (- expected 4))))
                                            finally (when (eq type :full)
                                                      (rove:ok (not (nth-value 1 (sql-iterator-next iterator))))
                                                      (rove:ok (= closed 1))
                                                      (rove:ok (not (nth-value 1 (sql-iterator-next iterator))))
                                                      (rove:ok (= right-next 3))))
                                   (close-sql-iterator iterator))
                                 (rove:ok (= closed 1)))))))

(rove:deftest nested-loop-drivers-reserve-work-memory-for-right-matches
    (let* ((right-row (vector (make-string 128 :initial-element #\x)))
           ;; The pull replay index costs sixteen bytes per buffered row.
           (*query-work-memory-bytes* (+ 16 (compact-query-row-charge (list right-row nil nil) nil)))
           (*query-temp-file-limit-bytes* 0)
           (*query-temp-directory* (uiop:temporary-directory))
           (*query-row-presence* nil)
           (*datum-origin-capture* nil))
      (dolist (type '(:inner :full))
        (let ((join (list :type type :qual '(:bool t) :left-width 1 :right-width 1))
              (expected (if (eq type :full) "53400" :row)))
          (flet ((outcome (operation)
                   (handler-case (funcall operation)
                     (pg-error (error) (pg-error-sqlstate error))))
                 (single-row (row)
                   (let ((pending t))
                     (make-sql-iterator
                      (lambda ()
                        (when pending
                          (setf pending nil)
                          (values row t)))))))

            (with-query-temp-files ()
                                   (let ((iterator (make-nested-loop-iterator join (single-row #(1)) (single-row right-row))))
                                     (unwind-protect
                                          (rove:ok
                                           (equal expected (outcome (lambda ()
                                                                      (when (nth-value 1 (sql-iterator-next iterator))
                                                                        :row)))))
                                       (close-sql-iterator iterator)))))))))
