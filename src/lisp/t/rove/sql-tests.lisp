;;;; sql-tests.lisp -- migrated unit regressions; run with pg-unit-tests.
(in-package #:pg)

#-big-endian
(rove:deftest postgres-octet-hash-matches-c-tail-and-block-lengths
    ;; C's hashtext and hashtextextended under C collation, on a little-endian host.
    (let ((bytes (sb-ext:string-to-octets "PostgreSQL-inet-UUID-octets_1234567890"
                                          :external-format :ascii)))
      (dolist (sample '((0 -1477818771 -3572798848792235293)
                        (1 279666139 3074797806689124241)
                        (2 -1548174891 5123953437724247702)
                        (3 1674701388 7090944502392879272)
                        (4 1500751045 5463752478078516941)
                        (5 935807550 -2689572576532305728)
                        (6 -431798747 -5994009785997659807)
                        (7 -1148297526 -4831808600698699939)
                        (8 -1181047618 -6974017251959423063)
                        (9 -420006211 9048643521468229637)
                        (10 -1696465276 714426876057922416)
                        (11 12732993 -8778467512458004696)
                        (12 1313312856 -1404081788407003705)
                        (24 -824322397 -1451714139628765388)))
        (destructuring-bind (size hash seeded-hash) sample
          (let ((prefix (subseq bytes 0 size)))
            (rove:ok (= (postgres-hash-octets prefix) hash))
            (rove:ok (= (postgres-hash-octets-extended prefix -17) seeded-hash)))))))

(rove:deftest numeric-hash-join-key-preserves-scale-independent-equality
    (let ((slots #(0)) (types #(:numeric)))
      (dolist (pair (list (cons 1 (make-sql-decimal 100 2))
                          (cons (make-sql-decimal 12 1) (make-sql-decimal 120 2))
                          (cons :numeric-nan :numeric-nan)))
        (let ((left (vector (car pair))) (right (vector (cdr pair))))
          (rove:ok (hash-join-keys-equal-p left right slots slots types))
          (rove:ok (= (hash-join-row-hash left slots types)
                      (hash-join-row-hash right slots types)))))))

(rove:deftest join-match-map-caps-the-backing-vector
    (let ((*query-temp-directory* (uiop:temporary-directory)))
      (with-query-temp-files
        (with-query-match-map (map 37)
          (dotimes (i 37) (query-match-map-append map))
          (rove:ok (= 37 (array-total-size (query-match-map-bytes map))))
          (query-match-map-mark map 36)
          (query-match-map-append map)
          (rove:ok (query-match-map-pathname map))
          (query-match-map-finish map)
          (rove:ok (query-match-map-matched-p map 36))
          (rove:ok (not (query-match-map-matched-p map 37)))))))

(rove:deftest inner-hash-join-isolates-oversized-build-rows
    (let ((*query-temp-directory* (uiop:temporary-directory))
          (closed 0)
          (wide (make-string 4096 :initial-element #\x))
          (matches nil))
      (with-query-temp-files
        (flet ((input (rows)
                 (make-sql-iterator (lambda () (when rows (values (pop rows) t)))
                                    (lambda () (incf closed)))))
          (let ((join (make-hash-join-iterator
                       (input (list #(1) #(2)))
                       (input (list #(1 "small") (vector 1 wide) #(2 "other")))
                       #(0) #(0) #(:int4) :memory-limit 256)))
            (unwind-protect
                 (map-sql-iterator join (lambda (row) (push (aref row 2) matches)))
              (close-sql-iterator join)))
          (close-sql-iterator (make-hash-join-iterator (input nil) (input nil) #(0) #(0) #(:int4))))
        (rove:ok (null (query-temp-owned-pathnames))))
      (rove:ok (equal (sort matches #'string<) (list "other" "small" wide)))
      (rove:ok (= closed 4))))

(rove:deftest full-hash-join-emits-unmatched-build-rows-per-block
    (let ((*query-temp-directory* (uiop:temporary-directory))
          (expected (list (list 0 0 #(101 102)) (list 1 +null+ #(101))
                          (list 2 +null+ #(101)) (list 3 +null+ #(101))
                          (list +null+ 10 #(102)) (list +null+ 11 #(102))
                          (list +null+ 12 #(102)) (list +null+ 13 #(102)))))
      (dolist (budget '(1 65536))
        (with-query-temp-files
          (flet ((input (rows source)
                   (make-sql-iterator
                    (lambda () (when rows (values (pop rows) t nil nil (vector source)))))))
            (let ((join (make-hash-join-iterator
                         (input (list #(1 0) #(1 1) (vector +null+ 2) #(2 3)) 101)
                         (input (list #(1 0) #(1 10) #(1 11) (vector +null+ 12) #(3 13)) 102)
                         #(0) #(0) #(:int4) :memory-limit budget
                         :preserve-probe-width 2 :preserve-build-width 2
                         :residual (lambda (row) (= (aref row 1) (aref row 3)))))
                  (actual nil))
              (unwind-protect
                   (map-sql-iterator join
                                     (lambda (row)
                                       (push (list (aref row 1) (aref row 3) *query-row-presence*) actual)))
                (close-sql-iterator join))
              (rove:ok (= (length actual) (length expected)))
              (rove:ok (null (set-exclusive-or actual expected :test #'equalp)))
              (rove:ok (null (query-temp-owned-pathnames)))))))))

(rove:deftest full-hash-join-reads-single-block-probe-partitions-once
    (let ((*query-temp-directory* (uiop:temporary-directory))
          (*statement-resource-usage* (make-statement-resource-usage))
          (stats (make-hash-join-stats)))
      (flet ((partition (key)
               (logand (hash-join-row-hash (vector key) #(0) #(:int4))
                       (1- +hash-join-batch-count+)))
             (input (rows)
               (make-sql-iterator (lambda () (when rows (values (pop rows) t))))))
        (let* ((other (loop for key from 1 to 100
                            unless (= (partition key) (partition 0)) return key))
               (build (list #(0 12) (vector other 20)))
               (charge (hash-join-row-charge (first build) nil nil))
               (actual nil))
          (with-query-temp-files
            (let ((join (make-hash-join-iterator
                         (input (list #(0 10) (vector other 20))) (input build)
                         #(0) #(0) #(:int4) :stats stats
                         ;; The one-eighth match-map reserve leaves exactly CHARGE.
                         :memory-limit (floor (* 8 charge) 7)
                         :preserve-probe-width 2 :preserve-build-width 2
                         :residual (lambda (row) (= (aref row 1) (aref row 3))))))
              (unwind-protect
                   (map-sql-iterator join (lambda (row) (push (list (aref row 1) (aref row 3)) actual)))
                (close-sql-iterator join)))
            (rove:ok (null (query-temp-owned-pathnames))))
          (rove:ok (= (hash-join-stats-spill-batches stats) 2))
          (rove:ok (= (hash-join-stats-build-blocks stats) 2))
          (rove:ok (and (= (length actual) 3)
                        (null (set-exclusive-or actual (list (list 10 +null+) (list +null+ 12) '(20 20))
                                                :test #'equal))))
          (let ((written (statement-resource-usage-spill-written-bytes *statement-resource-usage*))
                (read (statement-resource-usage-spill-read-bytes *statement-resource-usage*)))
            (rove:ok (and (plusp written) (= written read))))))))

(rove:deftest hash-join-initial-fanout-reserves-writer-memory
    (let* ((work-memory 65536)
           (replay-limit (hash-join-replay-build-memory work-memory (floor work-memory 8))))
      (rove:ok (= (hash-join-initial-batch-count work-memory nil replay-limit nil) 8))
      (rove:ok (= (hash-join-initial-batch-count work-memory (* 8 replay-limit) replay-limit nil) 8))
      (rove:ok (= (hash-join-initial-batch-count work-memory (1+ (* 8 replay-limit)) replay-limit nil) 16))
      (let ((fanout (hash-join-initial-batch-count work-memory (* 80 replay-limit) replay-limit nil)))
        (rove:ok (= fanout 32))
        (rove:ok (<= (* fanout +hash-join-writer-charge+) (floor work-memory 2)))
        (rove:ok (= (+ (hash-join-initial-build-memory work-memory t)
                       +hash-join-writer-reserve+)
                    work-memory)))
      (dolist (filter-p '(nil t))
        (let ((threshold (+ (* 2 16 +hash-join-writer-charge+)
                            (if filter-p +hash-join-spill-filter-bytes+ 0)))
              (estimate (* 80 replay-limit)))
          (rove:ok (= (hash-join-initial-batch-count (1- threshold) estimate replay-limit filter-p) 8))
          (rove:ok (= (hash-join-initial-batch-count threshold estimate replay-limit filter-p) 16))))))

(rove:deftest hash-join-build-admission-ignores-an-overestimate
    (let* ((*query-temp-directory* (uiop:temporary-directory))
           (work-memory 65536)
           (row-charge (hash-join-row-charge #(65535) nil nil))
           (row-count (floor (hash-join-initial-build-memory work-memory t) row-charge))
           (stats (make-hash-join-stats))
           (found nil))
      (with-query-temp-files
        (flet ((input ()
                 (let ((key 0))
                   (make-sql-iterator
                    (lambda ()
                      (when (< key row-count)
                        (values (vector (prog1 key (incf key))) t)))))))
          (let ((join (make-hash-join-iterator
                       (input) (input) #(0) #(0) #(:int4) :stats stats
                       :memory-limit work-memory :estimated-build-bytes (* 16 work-memory)
                       :preserve-probe-width 1 :preserve-build-width 1)))
            (unwind-protect
                 (map-sql-iterator join (lambda (row) (push row found)))
              (close-sql-iterator join))))
        (rove:ok (null (query-temp-owned-pathnames))))
      (rove:ok (= (length found) row-count))
      (rove:ok (every (lambda (row) (eql (aref row 0) (aref row 1))) found))
      (rove:ok (zerop (hash-join-stats-spill-batches stats)))))

(rove:deftest left-hash-join-replays-unmatched-rows-once
    (let ((*query-temp-directory* (uiop:temporary-directory)))
      (dolist (budget '(256 65536))
        (with-query-temp-files
          (flet ((input (rows)
                   (make-sql-iterator (lambda () (when rows (values (pop rows) t))))))
            (let* ((probe (loop for id below 80 collect (vector 1 id)))
                   (build (loop for id below 16 collect (vector 1 id)))
                   (join (make-hash-join-iterator
                          (input (list* (vector +null+ 80) #(2 81) probe))
                          (input build) #(0) #(0) #(:int4) :memory-limit budget
                          :preserve-probe-width 2
                          :residual (lambda (row) (= (aref row 1) (aref row 3)))))
                   (seen (make-array 82 :initial-element 0)))
              (unwind-protect
                   (map-sql-iterator join
                                     (lambda (row)
                                       (let ((id (aref row 1)))
                                         (incf (aref seen id))
                                         (rove:ok (eql (aref row 3) (if (< id 16) id +null+))))))
                (close-sql-iterator join))
              (rove:ok (every (lambda (count) (= count 1)) seen))
              (rove:ok (null (query-temp-owned-pathnames)))))))))

(rove:deftest inner-hash-join-spills-and-replays-skewed-batches
    (let ((*query-temp-directory* (uiop:temporary-directory)))
      (with-query-temp-files
        (dolist (skewed '(nil t))
          (let* ((build (loop for n below 35 collect (vector (if skewed 1 (mod n 10)) n)))
                 (probe (loop for n below 19 collect (vector (if skewed 1 (mod n 10)) n)))
                 (expected (loop for left in probe append
                                                   (loop for right in build
                                                         when (and (= (aref left 0) (aref right 0))
                                                                   (< (aref left 1) (aref right 1)))
                                                           collect (+ (* 100 (aref left 1)) (aref right 1)))))
                 (result nil))
            (flet ((input (rows source)
                     (make-sql-iterator
                      (lambda () (when rows (values (pop rows) t nil nil (vector source)))))))
              (let ((join (make-hash-join-iterator
                           (input probe 101) (input build 102) #(0) #(0) #(:int4)
                           :memory-limit 420 :residual (lambda (row) (< (aref row 1) (aref row 3))))))
                (unwind-protect
                     (map-sql-iterator join
                                       (lambda (row)
                                         (rove:ok (equalp #(101 102) *query-row-presence*))
                                         (push (+ (* 100 (aref row 1)) (aref row 3)) result)))
                  (close-sql-iterator join))))
            (rove:ok (equal (sort expected #'<) (sort result #'<)))
            (rove:ok (null (query-temp-owned-pathnames))))))))

(rove:deftest inner-hash-join-retains-duplicates-and-row-presence
    (let ((closed 0)
          (result nil)
          (*datum-origin-capture* t))
      (flet ((input (rows source)
               (make-sql-iterator
                (lambda ()
                  (when rows (values (pop rows) t #(nil nil nil) nil (vector source))))
                (lambda () (incf closed)))))
        (let ((join (make-hash-join-iterator
                     (input (list #(1 "a" 12) #(2 "b" 20) (vector +null+ "a" 30)) :probe)
                     (input (list #(1 "a" 40) #(1 "a" 41) #(1 "A" 50)
                                  #(2 "b" 60) (vector +null+ "a" 70)) :build)
                     #(0 1) #(0 1) #(:int4 :text) :memory-limit 4096
                     :residual (lambda (row) (< (aref row 5) 60)))))
          (unwind-protect
               (loop
                 (multiple-value-bind (row present origins toast presence) (sql-iterator-next join)
                   (declare (ignore toast))
                   (unless present (return))
                   (rove:ok (equalp presence #(:probe :build)))
                   (rove:ok (= (length origins) 6))
                   (push (aref row 5) result)))
            (close-sql-iterator join)
            (close-sql-iterator join))))
      (rove:ok (equal '(40 41) (sort result #'<)))
      (rove:ok (= 2 closed))))

(rove:deftest query-plan-walker-follows-only-declared-child-slots
    (let* ((opaque (list :index-scan 999 :literal))
           (seed (list :scan 1))
           (work (list :worktable-scan 2))
           (derived (list :subquery-scan 3 opaque work))
           (recursive (list :recursive-union opaque seed derived))
           (cte (list :cte-scan 4))
           (join (list :join opaque recursive cte))
           (aggregate (list :aggregate opaque opaque join))
           (distinct (list :distinct opaque aggregate))
           (append-node (list :append (list (list :arm distinct opaque)
                                            (list :arm seed opaque))))
           (tree (list :with-ctes (list opaque) append-node))
           (nodes (collect-query-plan-nodes tree))
           (rebased (rebase-select-plan-tree tree 10)))
      (let ((expected (list tree append-node distinct aggregate join
                            recursive seed derived work cte seed)))
        (rove:ok (and (= (length expected) (length nodes))
                      (every #'eq expected nodes))))
      (rove:ok (equal (mapcar #'second (remove-if-not #'query-plan-relation-node-p
                                                      (collect-query-plan-nodes rebased)))
                      '(11 13 12 14 11)))
      (rove:ok (= 999 (second (first (second rebased)))))
      (rove:ok (= 999 (second (third (first (second (third rebased)))))))
      (rove:ok (= 1 (second seed)))))

(rove:deftest query-plan-validates-every-index-before-leasing
    (let* ((table (make-pg-class :oid 42 :name "example" :relfilenode 44 :columns #()))
           (index (make-pg-index :oid 43 :table-oid 42 :relfilenode 45 :columns '(1)))
           (path (make-select-scan-path :kind :index-scan :index index))
           (relation (list :table table :path path))
           (relations (list relation relation)))
      (flet ((leases (index-oid)
               (query-plan-index-relfilenodes
                (%make-query-plan
                 :physical (list :nested-loop-join nil
                                 '(:index-scan 0 42 43)
                                 (list :index-scan 1 42 index-oid)))
                relations)))
        (rove:ok (null (matching-physical-index-path '(:index-scan 0 42 43)
                                                     (list :table table))))
        (rove:ok (equal '(45) (leases 43)))
        ;; Sharing a lease must not hide a stale handle on the second scan.
        (rove:ok (handler-case (progn (leases 46) nil)
                   (simple-error (condition)
                     (string= "Physical IndexScan has no matching registered index"
                              (simple-condition-format-control condition))))))))

(rove:deftest boolean-tests-coerce-unknown-operands
    (flet ((evaluate (sql)
             (let* ((ast (first (parse-statements sql)))
                    (expression (getf (first (getf ast :targets)) :expr)))
               (eval-expr (analyze-expr expression nil) nil))))
      (dolist (sql '("SELECT 'true' IS TRUE"
                     "SELECT 'false' IS NOT TRUE"
                     "SELECT NULL IS NOT FALSE"
                     "SELECT FALSE IS FALSE"))
        (rove:ok (eq t (evaluate sql))))
      (dolist (sql '("SELECT 'true' IS FALSE"
                     "SELECT 'false' IS NOT FALSE"
                     "SELECT NULL IS TRUE"))
        (rove:ok (null (evaluate sql))))
      (dolist (case '(("SELECT 0 IS FALSE" "42804")
                      ("SELECT 'garbage' IS FALSE" "22P02")))
        (rove:ok (equal (second case)
                        (handler-case (evaluate (first case))
                          (pg-error (condition) (pg-error-sqlstate condition))))))))

(rove:deftest record-comparisons-check-field-operators
    (flet ((record (type value)
             (make-sql-record :fields (list (list "v" type)) :values (vector value)))
           (failure (thunk)
             (handler-case (progn (funcall thunk) nil)
               (pg-error (condition) (pg-error-sqlstate condition)))))
      (dolist (value (list "{}" +null+))
        (let* ((json (record :json value))
               (nested (record :record json)))
          (dolist (row (list json nested))
            (dolist (operation (list (lambda () (sql-compare "=" row row))
                                     (lambda () (sql-compare "<>" row row))
                                     (lambda () (compare-3way row row))
                                     (lambda () (sql-group-value-key row :record))))
              (rove:ok (equal "42883" (failure operation)))))))
      (let ((jsonb (record :jsonb (sql-jsonb-input "{}")))
            (absent +null+))
        (rove:ok (sql-compare "=" jsonb jsonb))
        (rove:ok (zerop (compare-3way jsonb jsonb)))
        (rove:ok (equal (sql-group-value-key jsonb :record)
                        (sql-group-value-key (record :jsonb (sql-jsonb-input "{}")) :record)))
        (rove:ok (eq +null+ (sql-compare "=" absent absent))))))

(rove:deftest record-comparisons-stop-at-decisive-fields
    (let* ((fields '(("id" :int4) ("j" :json)))
           (left (make-sql-record :fields fields :values #(1 "{}")))
           (right (make-sql-record :fields fields :values #(2 "{}"))))
      (rove:ok (not (sql-compare "=" left right)))
      (rove:ok (sql-compare "<>" left right))
      (rove:ok (minusp (compare-3way left right)))))

(rove:deftest record-grouping-compares-only-reached-fields
    (dolist (memory '(1 100000))
      (let ((*query-work-memory-bytes* memory)
            (*query-temp-directory* (uiop:temporary-directory)))
        (dolist (fixture '(("(SELECT q AS r,id FROM (SELECT 1 AS id,'{}'::json AS j UNION ALL SELECT 2,NULL::json) q) s"
                            (("(1,{})" 1) ("(2,)" 1)) (("(1,{})" 1) ("(2,)" 2)))
                           ("(SELECT q AS r,id FROM (SELECT 1 AS id,NULL::json AS j) q) s"
                            (("(1,)" 1)) (("(1,)" 1)))
                           ("(SELECT q AS r,id FROM (SELECT 1 AS id,'{}'::json AS j) q) s"
                            (("(1,{})" 1)) (("(1,{})" 1)))))
          (loop for aggregate in '("count(*)" "sum(id)")
                for expected in (rest fixture)
                for sql = (format nil "SELECT r::text,~a FROM ~a GROUP BY r ORDER BY r"
                                  aggregate (first fixture))
                do (rove:ok (equal expected (subquery-test-rows sql)) sql)))
        (rove:ok (equal '(("(1,{})" 1) ("(2,)" 2))
                        (subquery-test-rows
                         "WITH s AS (SELECT q AS r,id FROM (SELECT 1 AS id,'{}'::json AS j UNION ALL SELECT 2,NULL::json) q) SELECT r::text,sum(id) FROM s GROUP BY r ORDER BY r")))
        (rove:ok (equal '(("(1,{})" 2))
                        (subquery-test-rows
                         "SELECT r::text,count(*) FROM (SELECT q AS r FROM (SELECT 1 AS id,'{}'::jsonb AS j UNION ALL SELECT 1,'{}'::jsonb) q) s GROUP BY r")))))
  (dolist (json '("'{}'::json" "NULL::json"))
    (let ((sql (format nil "SELECT r,count(*) FROM (SELECT q AS r FROM (SELECT 1 AS id,~a AS j UNION ALL SELECT 1,~a) q) s GROUP BY r" json json)))
      (rove:ok (signals-sqlstate-p "42883" (subquery-test-rows sql))
               sql))))

(cl-spec:defproperty record-grouping-prefix-determines-groups
    ((prefix (range integer -10000 10000)) (delta (range integer 1 100)))
  (:about make-sorted-aggregate-iterator grouping-rows-equal-p)
  (:trials (:normal 100))
  (let* ((fields '(("id" :int4) ("j" :json)))
         (rows (list (vector (make-sql-record :fields fields :values (vector prefix "{}")))
                     (vector (make-sql-record :fields fields :values (vector (+ prefix delta) +null+)))))
         (result nil))
    (map-rove-sorted-aggregate (reverse rows)
                               '((:col 1 :type :record)) '((:kind :count :input nil))
                               (lambda (row) (push (list (aref (sql-record-values (aref row 0)) 0) (aref row 1)) result)))
    (equal (reverse result) (list (list prefix 1) (list (+ prefix delta) 1)))))

(rove:deftest generated-record-grouping-prefix
    (unit-check-property 'record-grouping-prefix-determines-groups :expected-trials 100))

(rove:deftest record-distinct-lineage-stops-at-slot-and-volatility-boundaries
    (let ((sql "SELECT DISTINCT r FROM (SELECT c AS c,q AS r FROM (SELECT '{}'::json AS j) c CROSS JOIN (SELECT 1 AS id UNION ALL SELECT 2) q) s GROUP BY r"))
      (rove:ok (= 2 (length (subquery-test-rows sql))))))

(rove:deftest record-distinct-volatile-projection-is-a-barrier
    (let ((sql "SELECT DISTINCT r FROM (SELECT q AS r,random() AS x FROM (SELECT '{}'::json AS j) q) s CROSS JOIN (SELECT 1 AS n UNION ALL SELECT 2) n"))
      (rove:ok (signals-sqlstate-p "42883" (subquery-test-rows sql)) sql)))

(rove:deftest distinct-on-keys-use-aliases-ordinals-and-hidden-expressions
    (let* ((ast (first (parse-statements
                        "SELECT DISTINCT ON (chosen, 2, 1 + 4) 7 AS chosen, 2 AS other")))
           (chosen (analyze-expr (getf (first (getf ast :targets)) :expr) nil))
           (other (analyze-expr (getf (second (getf ast :targets)) :expr) nil))
           (targets (list (list :name "chosen" :expr chosen)
                          (list :name "other" :expr other)))
           (keys (analyze-select-distinct-on
                  (getf ast :distinct-on) nil targets (list (cons other t) (cons chosen nil)))))
      (rove:ok (eq (first keys) chosen))
      (rove:ok (eq (second keys) other))
      (rove:ok (= (eval-expr (third keys) #()) 5))
      (dolist (sql '("SELECT DISTINCT ON (1) 7 AS chosen, 2 AS other ORDER BY other, chosen"
                     "SELECT DISTINCT ON (3) 7 AS chosen, 2 AS other"
                     "SELECT DISTINCT ON (1) x, x FROM (VALUES (7)) AS q(x) ORDER BY 2"))
        (rove:ok (signals-sqlstate-p "42P10" (subquery-test-rows sql))
                 sql))))

(rove:deftest instrumented-distinct-on-closes-sort-readers
    (let* ((ast (first (parse-statements
                        "SELECT DISTINCT ON (k) k FROM (VALUES (1),(1),(2)) v(k) ORDER BY k")))
           (plan (plan-select-query ast))
           (relations (getf (query-plan-prepared plan) :relations))
           (*query-plan-instrumentation-p* :rows))
      (dolist (pull-p '(nil t))
        (let* ((*sql-open-iterators* (make-sql-iterator-registry))
               (input (make-resumable-query-plan-iterator plan relations)))
          (unwind-protect
               (when pull-p (rove:ok (nth-value 1 (sql-iterator-next input))))
            (close-sql-iterator input))
          (rove:ok (zerop (sql-iterator-registry-count *sql-open-iterators*)))))))

(cl-spec:defproperty record-prefix-determines-comparison
    ((prefix (range integer -10000 10000)) (delta (range integer 1 100)))
  (:about compare-sql-records sql-compare compare-3way)
  (:trials (:normal 200))
  (let* ((fields '(("id" :int4) ("j" :json)))
         (left (make-sql-record :fields fields :values (vector prefix +null+)))
         (right (make-sql-record :fields fields :values (vector (+ prefix delta) "{}"))))
    (and (not (sql-compare "=" left right))
         (sql-compare "<>" left right)
         (sql-compare "<" left right)
         (sql-compare ">" right left))))

(rove:deftest generated-record-prefix-comparison
    (unit-check-property 'record-prefix-determines-comparison :expected-trials 200))

(defun map-rove-sorted-distinct (rows keys function)
  (with-query-temp-files ()
                         (let* ((order (mapcar (lambda (key) (list (list :sort-output (second key)))) keys))
                                (sorted (make-select-sort-iterator (make-rove-row-iterator rows) order))
                                (iterator (make-sorted-distinct-iterator sorted keys)))
                           (unwind-protect (map-sql-iterator iterator function)
                             (close-sql-iterator iterator)))))

(rove:deftest record-distinct-sorts-with-bounded-memory
    (dolist (memory '(1 100000))
      (let ((*query-work-memory-bytes* memory)
            (*query-temp-directory* (uiop:temporary-directory)))
        (flet ((record (id type value)
                 (make-sql-record :fields (list '("id" :int4) (list "j" type))
                                  :values (vector id value))))
          (dolist (case (list (list (list (record 1 :json "{}")) '(1))
                              (list (list (record 2 :json "{}") (record 1 :json "{}")) '(1 2))
                              (list (list (record 1 :jsonb (sql-jsonb-input "{}"))
                                          (record 1 :jsonb (sql-jsonb-input "{}"))) '(1))))
            (let ((result nil))
              (map-rove-sorted-distinct
               (mapcar (lambda (record) (let ((row (vector record))) (cons row row))) (first case))
               '((:col 1 :type :record))
               (lambda (row) (push (aref (sql-record-values (aref (car row) 0)) 0) result)))
              (rove:ok (equal (reverse result) (second case)))))
          (let* ((record (record 1 :json "{}"))
                 (values (vector record)))
            (rove:ok
             (signals-sqlstate-p "42883" (map-rove-sorted-distinct
                                          (list (cons values values) (cons values values))
                                          '((:col 1 :type :record)) (lambda (row) (declare (ignore row)))))))))))

(rove:deftest record-distinct-preserves-constant-projection-lineage
    (dolist (sql '("SELECT DISTINCT r FROM (SELECT q AS r FROM (SELECT '{\"a\":1}'::json AS j) q) s CROSS JOIN (SELECT 1 AS n UNION ALL SELECT 2) n"
                   "WITH s AS (SELECT q AS r FROM (SELECT '{\"a\":1}'::json AS j) q) SELECT DISTINCT r FROM s CROSS JOIN (SELECT 1 AS n UNION ALL SELECT 2) n"
                   "SELECT DISTINCT renamed FROM (SELECT r AS renamed FROM (SELECT q AS r FROM (SELECT '{\"a\":1}'::json AS j) q) s) t CROSS JOIN (SELECT 1 AS n UNION ALL SELECT 2) n"
                   "SELECT DISTINCT r FROM (SELECT 7 AS preceding, q AS r FROM (SELECT '{\"a\":1}'::json AS j) q) s CROSS JOIN (SELECT 1 AS n UNION ALL SELECT 2) n"))
      (let ((rows (subquery-test-rows sql)))
        (rove:ok (= 1 (length rows)) sql)
        (rove:ok (equal "{\"a\":1}" (aref (sql-record-values (first (first rows))) 0)))))
  (let ((rows (subquery-test-rows "SELECT DISTINCT r, n FROM (SELECT q AS r FROM (SELECT '{\"a\":1}'::json AS j) q) s CROSS JOIN (SELECT 1 AS n UNION ALL SELECT 2) n ORDER BY n")))
    (rove:ok (equal '(1 2) (mapcar #'second rows))
             "pruning the constant record retains the varying DISTINCT key"))
  (dolist (sql '("WITH s AS MATERIALIZED (SELECT q AS r FROM (SELECT '{\"a\":1}'::json AS j) q) SELECT DISTINCT r FROM s CROSS JOIN (SELECT 1 AS n UNION ALL SELECT 2) n"
                 "SELECT DISTINCT r FROM (SELECT q AS r FROM (SELECT '{\"a\":1}'::json AS j) q LIMIT 1) s CROSS JOIN (SELECT 1 AS n UNION ALL SELECT 2) n"
                 "SELECT DISTINCT r FROM (SELECT q AS r FROM (SELECT 1 AS n UNION ALL SELECT 2) n LEFT JOIN (SELECT '{\"a\":1}'::json AS j) q ON n.n = 1) s CROSS JOIN (SELECT 1 AS m UNION ALL SELECT 2) m"))
    (rove:ok (signals-sqlstate-p "42883" (subquery-test-rows sql))
             sql)))

(cl-spec:defproperty record-distinct-projection-depth
    ((depth (range integer 0 6)) (payload (range integer -1000 1000)))
  (:about constant-distinct-record-p)
  (:trials (:normal 40))
  (let ((source (format nil "SELECT q AS r FROM (SELECT '~d'::json AS j) q" payload)))
    (dotimes (index depth)
      (setf source (format nil "SELECT r FROM (~a) alias~d" source index)))
    (let* ((sql (format nil "SELECT DISTINCT r FROM (~a) s CROSS JOIN (SELECT 1 AS n UNION ALL SELECT 2) n" source))
           (plan (plan-select-query (first (parse-statements sql))))
           (prepared (query-plan-prepared plan)))
      (null (select-distinct-keys prepared)))))

(rove:deftest generated-record-distinct-projection-lineage
    (unit-check-property 'record-distinct-projection-depth :expected-trials 40))

(rove:deftest test-sql-strict-let-evaluation
    (let ((evaluations '()))
      (rove:ok (eq +null+
                   (sql-strict-let ((left (progn (push :left evaluations) +null+))
                                    (right (progn (push :right evaluations) 7)))
                     :body-must-not-run))
               "strict let returns NULL when any binding is NULL")
      (rove:ok (equal (nreverse evaluations) '(:left :right))
               "strict let evaluates every binding once before NULL check"))
  (let ((evaluations 0))
    (rove:ok (= 9
                (sql-strict-let ((left (progn (incf evaluations) 4))
                                 (right (progn (incf evaluations) 5)))
                  (+ left right)))
             "strict let returns body result for non-NULL bindings")
    (rove:ok (= evaluations 2) "strict let bindings run once each")))

(rove:deftest test-analyzed-function-evaluation-order
    (let ((*backend* (make-backend)))
      (flet ((evaluate (sql)
               (let* ((statement (first (parse-statements sql)))
                      (target (first (getf statement :targets))))
                 (eval-expr (analyze-expr (getf target :expr) nil) nil))))
        (dolist (type '("numeric" "float8"))
          (session-set-application-name "trace")
          (rove:ok
           (eq +null+
               (evaluate
                (format nil
                        "SELECT power(
 CASE WHEN set_config('application_name',
   current_setting('application_name')||':left',false) IS NOT NULL
 THEN NULL::~a END,
 CASE WHEN set_config('application_name',
   current_setting('application_name')||':right',false) IS NOT NULL
 THEN 2::~a END)"
                        type type)))
           "a strict typed call returns NULL")
          (rove:ok (equal "trace:left:right" (sql-setting-value "application_name"))
                   "all arguments run once in order before the strict NULL check"))
        (rove:ok
         (equal "trace:left:right:fallback"
                (evaluate
                 "SELECT set_config('application_name',current_setting('application_name')||':fallback',false)"))
         "ordinary calls retain their side effects and accept SQL false")
        (rove:ok (equal "trace:left:right:fallback"
                        (evaluate "SELECT current_setting('application_name')"))
                 "ordinary calls use the existing function evaluator"))))

(rove:deftest named-routine-result-catalog-roundtrip
    (let* ((routine (make-pg-routine :oid 17001 :schema "public" :name "named"
                                     :result-type :record :result-row-type-oid 17002
                                     :returns-set-p t :language :plpgsql :owner 10))
           (restored (routine-from-sexp (routine-to-sexp routine))))
      (rove:ok (eql 17002 (pg-routine-result-row-type-oid restored)))
      (rove:ok (null (pg-routine-result-fields restored)))
      (rove:ok (not (pg-routine-declared-outputs-p restored)))
      (setf (pg-routine-result-row-type-oid routine) nil)
      (let ((legacy (routine-to-sexp routine)))
        (rove:ok (not (member :result-row-type-oid legacy)))
        (rove:ok (null (pg-routine-result-row-type-oid (routine-from-sexp legacy)))))))

(rove:deftest direct-return-query-select-preserves-shape-and-fallback
    (flet ((statement (sql)
             (first (parse-statements sql))))
      (let ((setting (statement "SELECT current_setting('zz_pg_lisp_missing_parameter')"))
            (nested (statement "SELECT (SELECT 2)"))
            (empty (statement "SELECT 2 WHERE false"))
            (rows nil))
        (rove:ok (direct-plpgsql-return-query-targets (prepare-select setting)))
        (rove:ok (null (direct-plpgsql-return-query-targets (prepare-select nested))))
        (rove:ok (null (direct-plpgsql-return-query-targets (prepare-select empty))))
        (flet ((receive-row (row)
                 (push (copy-seq row) rows)
                 nil))
          (rove:ok (signals-sqlstate-p "42804" (map-plpgsql-return-query-select setting '(("value" :int4)) #'receive-row)))
          (map-plpgsql-return-query-select empty '(("value" :int4)) #'receive-row)
          (map-plpgsql-return-query-select nested '(("value" :int4)) #'receive-row)
          (map-plpgsql-return-query-select (statement "SELECT 3") '(("value" :int4)) #'receive-row)
          (rove:ok (equalp rows '(#(3) #(2))))))))

(rove:deftest loop-return-query-projects-live-values-and-owns-literals
    (let* ((variable (make-plpgsql-variable :name "i" :type :int4 :typmod -1 :value 4))
           (*plpgsql-execution-p* t)
           (*plpgsql-found-variable* (make-plpgsql-variable :name "found" :type :bool))
           (*plpgsql-variables* (list variable *plpgsql-found-variable*))
           (*plpgsql-loop-expressions* (make-plpgsql-loop-expression-cache :variables *plpgsql-variables*))
           (*plpgsql-routine* (make-pg-routine :name "loop_projection" :language :plpgsql
                                               :result-type :record
                                               :result-fields '(("n" :int8) ("payload" :bytea))))
           (*plpgsql-result-receiver-borrows-rows-p* nil)
           (rows nil)
           (*plpgsql-result-receiver* (lambda (record) (push (sql-record-values record) rows)))
           (query (first (parse-statements "SELECT i::bigint, '\\x6162'::bytea")))
           (statement (list :query query)))
      (execute-plpgsql-return-query statement)
      (let* ((cache (plpgsql-loop-expression-cache-expressions *plpgsql-loop-expressions*))
             (projection (cdr (assoc query cache :test #'eq))))
        (rove:ok projection)
        (rove:ok (plpgsql-variable-value *plpgsql-found-variable*))
        (rove:ok (= (aref (first rows) 0) 4))
        (setf (aref (aref (first rows) 1) 0) 0
              (plpgsql-variable-value variable) +null+)
        (execute-plpgsql-return-query statement)
        (rove:ok (eq projection (cdr (assoc query (plpgsql-loop-expression-cache-expressions *plpgsql-loop-expressions*)
                                            :test #'eq))))
        (rove:ok (eq (aref (first rows) 0) +null+))
        (rove:ok (equalp (aref (first rows) 1) #(97 98))))))

(rove:deftest loop-return-query-projects-single-row-scalar-selects
    (let* ((variable (make-plpgsql-variable :name "i" :type :int4 :typmod -1 :value 4))
           (*plpgsql-execution-p* t)
           (*plpgsql-found-variable* (make-plpgsql-variable :name "found" :type :bool))
           (*plpgsql-variables* (list variable *plpgsql-found-variable*))
           (*plpgsql-routine*
             (make-pg-routine :name "loop_projection" :language :plpgsql :result-type :record
                              :result-fields '(("n" :int8) ("bytes" :bytea)
                                               ("ascii" :varchar 8) ("unicode" :text))))
           (*plpgsql-result-receiver-borrows-rows-p* nil)
           (rows nil)
           (*plpgsql-result-receiver* (lambda (record) (push (sql-record-values record) rows)))
           (query (first (parse-statements
                          "SELECT (SELECT i::bigint), (SELECT (SELECT '\\x6162'::bytea)), (SELECT 'abc'::varchar(4)), (SELECT 'ž漢')")))
           (statement (list :query query)))
      (with-plpgsql-loop-context (nil)
        (execute-plpgsql-return-query statement)
        (let* ((cache (plpgsql-loop-expression-cache-expressions *plpgsql-loop-expressions*))
               (projection (cdr (assoc query cache :test #'eq))))
          (rove:ok projection)
          (setf (plpgsql-variable-value variable) +null+)
          (execute-plpgsql-return-query statement)
          (rove:ok (eq projection
                       (cdr (assoc query (plpgsql-loop-expression-cache-expressions *plpgsql-loop-expressions*)
                                   :test #'eq)))))
        (rove:ok (equalp rows (list (vector +null+ #(97 98) "abc" "ž漢")
                                    (vector 4 #(97 98) "abc" "ž漢"))))
        (dolist (sql '("SELECT (SELECT i WHERE false)"
                       "SELECT (SELECT i LIMIT 1)"
                       "SELECT (SELECT i UNION ALL SELECT i)"
                       "SELECT (SELECT i, i)"
                       "SELECT (SELECT count(*))"
                       "SELECT (SELECT 'x')::bytea"))
          (rove:ok (null (plpgsql-loop-return-query-projection (first (parse-statements sql)))))))))

(rove:deftest return-query-setting-targets-read-live-values
    (let* ((*catalog* (make-catalog :next-oid 20000))
           (*backend* (make-backend))
           (*plpgsql-loop-expressions*
             (make-plpgsql-loop-expression-cache :variables *plpgsql-variables*))
           (query (first (parse-statements
                          "SELECT pg_catalog.current_setting('TimeZone'), current_setting('zz_pg_lisp_missing_parameter', true)")))
           (fields '(("timezone" :text) ("missing" :text)))
           (rows nil))
      (let ((targets (prepare-plpgsql-return-query-setting-targets query t)))
        (rove:ok targets)
        (rove:ok (eq targets (prepare-plpgsql-return-query-setting-targets query t))))
      (let ((*query-plan-instrumentation-p* t))
        (rove:ok (null (prepare-plpgsql-return-query-setting-targets query))))
      (flet ((receive-row (row) (push row rows)))
        (map-plpgsql-return-query-select query fields #'receive-row t)
        (setf (gethash "timezone" (backend-settings *backend*)) "America/New_York")
        (map-plpgsql-return-query-select query fields #'receive-row t))
      (rove:ok (equalp rows (list (vector "America/New_York" +null+) (vector "UTC" +null+))))
      (let* ((shadow (make-pg-routine :oid 20001 :schema "public" :name "current_setting"
                                      :argument-types '(:text) :language :sql :result-type :text))
             (signature (pg-routine-signature shadow))
             (unqualified (first (parse-statements "SELECT current_setting('TimeZone')")))
             (qualified (first (parse-statements "SELECT pg_catalog.current_setting('TimeZone')")))
             (settings (backend-settings *backend*)))
        (setf (gethash signature (database-routines (current-database))) shadow)
        (rove:ok (prepare-plpgsql-return-query-setting-targets unqualified t))
        (setf (gethash "search_path" settings) "public, pg_catalog")
        (rove:ok (null (prepare-plpgsql-return-query-setting-targets unqualified t)))
        (rove:ok (prepare-plpgsql-return-query-setting-targets qualified t))
        (setf (gethash "search_path" settings) "pg_catalog, public")
        (rove:ok (prepare-plpgsql-return-query-setting-targets unqualified t)))))

(rove:deftest return-query-call-cache-rebinds-live-arguments
    (let* ((*catalog* (make-catalog :next-oid 20000))
           (*backend* (make-backend))
           (*plpgsql-execution-p* t)
           (*plpgsql-argument-values* (vector +null+))
           (*query-parameter-values* *plpgsql-argument-values*)
           (*select-plpgsql-return-query-call* :empty)
           (variable (make-plpgsql-variable :name "seed" :type :int4 :typmod -1
                                            :value +null+ :argument-slot 0))
           (*plpgsql-variables* (list variable))
           (database (current-database))
           (writer (make-catalog-transaction database))
           (query (first (parse-statements "CALL p12_rebind(seed, NULL)")))
           (omitted (first (parse-statements "CALL p12_default(seed)"))))
      (dolist (routine
               (list (make-pg-routine :oid 20001 :name "p12_rebind" :schema "public"
                                      :procedure-p t :result-type :record :result-fields '(("result" :int4))
                                      :argument-names '("seed") :argument-types '(:int4) :parameter-modes '(:in :out))
                     (make-pg-routine :oid 20002 :name "p12_rebind" :schema "pg_catalog"
                                      :procedure-p t :result-type :record :result-fields '(("result" :int4))
                                      :argument-names '("seed") :argument-types '(:int4) :parameter-modes '(:in :out))
                     (make-pg-routine :oid 20003 :name "p12_default" :schema "public"
                                      :procedure-p t :result-type :record :result-fields '(("result" :int4))
                                      :argument-names '("seed") :argument-types '(:int4) :parameter-modes '(:out :in)
                                      :argument-defaults (list (list :bound-default
                                                                     (list :const +null+ :explicit-cast t
                                                                           :type :int4 :typmod -1))))))
        (catalog-transaction-stage writer :routine (pg-routine-signature routine) routine))
      (setf (database-routines database)
            (database-routines (catalog-transaction-prepare-database writer database))
            (gethash "search_path" (backend-settings *backend*)) "public, pg_catalog")
      (let ((default-call (cached-plpgsql-return-query-call omitted)))
        (rove:ok (eq +null+ (eval-expr (first (third default-call)) nil)))
        (assign-plpgsql-variable variable 53 :int4)
        (let ((second-default-call (cached-plpgsql-return-query-call omitted)))
          (rove:ok (eq :const (caar (third second-default-call))))
          (rove:ok (eq +null+ (eval-expr (first (third second-default-call)) nil)))))
      (assign-plpgsql-variable variable +null+ :int4)
      (let ((first-call (cached-plpgsql-return-query-call query)))
        (rove:ok (eq :const (caar (third first-call))))
        (assign-plpgsql-variable variable 53 :int4)
        (let ((hit (cached-plpgsql-return-query-call query)))
          (rove:ok (eq :parameter (caar (third hit))))
          (rove:ok (eq hit (cached-plpgsql-return-query-call query)))
          (rove:ok (= 53 (eval-expr (first (third hit)) nil)))
          (rove:ok (= 20001 (getf (cdddr hit) :routine-oid))))
        (setf (gethash "search_path" (backend-settings *backend*)) "pg_catalog, public")
        (let ((other (cached-plpgsql-return-query-call query)))
          (rove:ok (= 20002 (getf (cdddr other) :routine-oid))))
        (let ((transaction (make-catalog-transaction database)))
          (setf (backend-catalog-transaction *backend*) transaction)
          (rove:ok (null (cached-plpgsql-return-query-call query)))))))

(rove:deftest loop-return-query-call-reuses-live-locals-and-literals
    (let* ((*catalog* (make-catalog :next-oid 20000))
           (*backend* (make-backend))
           (*plpgsql-execution-p* t)
           (*select-plpgsql-return-query-call* :empty)
           (variable (make-plpgsql-variable :name "i" :type :int4 :typmod -1 :value 17))
           (*plpgsql-variables* (list variable))
           (*plpgsql-loop-expressions*
             (make-plpgsql-loop-expression-cache :variables *plpgsql-variables*))
           (database (current-database))
           (writer (make-catalog-transaction database))
           (query (first (parse-statements "CALL p12_loop(i::bigint, 'é猫🙂'::text, NULL)"))))
      (loop for schema in '("public" "pg_catalog") for oid from 20001
            for routine = (make-pg-routine :oid oid :name "p12_loop" :schema schema
                                           :procedure-p t :result-type :record
                                           :result-fields '(("result" :int8))
                                           :argument-names '("seed" "label")
                                           :argument-types '(:int8 :text)
                                           :parameter-modes '(:in :in :out))
            do (catalog-transaction-stage writer :routine (pg-routine-signature routine) routine))
      (setf (database-routines database)
            (database-routines (catalog-transaction-prepare-database writer database))
            (gethash "search_path" (backend-settings *backend*)) "public, pg_catalog")
      (multiple-value-bind (call values) (cached-plpgsql-loop-return-query-call query)
        (rove:ok (null values))
        (rove:ok (= 17 (eval-expr (first (third call)) nil))))
      (assign-plpgsql-variable variable 53 :int4)
      (multiple-value-bind (call values) (cached-plpgsql-loop-return-query-call query)
        (rove:ok (equalp values #(53)))
        (rove:ok (= 20001 (getf (cdddr call) :routine-oid)))
        (let ((*query-parameter-values* values))
          (rove:ok (equal '(53 "é猫🙂")
                          (mapcar (lambda (expr) (eval-expr expr nil)) (third call)))))
        (assign-plpgsql-variable variable +null+ :int4)
        (multiple-value-bind (next next-values) (cached-plpgsql-loop-return-query-call query)
          (rove:ok (eq call next))
          (rove:ok (eq values next-values))
          (let ((*query-parameter-values* next-values))
            (rove:ok (eq +null+ (eval-expr (first (third next)) nil))))))
      (let ((*plpgsql-variables* (copy-list *plpgsql-variables*)))
        (rove:ok (null (cached-plpgsql-loop-return-query-call query))))
      (setf (gethash "search_path" (backend-settings *backend*)) "pg_catalog, public")
      (rove:ok (= 20002 (getf (cdddr (cached-plpgsql-loop-return-query-call query)) :routine-oid)))
      (setf (backend-catalog-transaction *backend*) (make-catalog-transaction database))
      (rove:ok (null (cached-plpgsql-loop-return-query-call query)))))

(rove:deftest dynamic-return-query-call-reuses-only-matching-typed-plans
    (let* ((*catalog* (make-catalog :next-oid 20000))
           (*backend* (make-backend))
           (*select-plpgsql-execute-cache* :pending)
           (*plpgsql-execute-cache* :pending)
           (*query-parameter-types* (vector :int4))
           (*query-parameter-values* (vector +null+))
           (database (current-database))
           (writer (make-catalog-transaction database)))
      (loop for (oid schema type) in '((20001 "public" :int4) (20002 "public" :int8)
                                       (20003 "pg_catalog" :int8))
            for routine = (make-pg-routine :oid oid :schema schema :name "p12_typed"
                                           :procedure-p t :result-type :record
                                           :result-fields '(("result" :int4))
                                           :argument-names '("seed") :argument-types (list type)
                                           :parameter-modes '(:in :out))
            do (catalog-transaction-stage writer :routine (pg-routine-signature routine) routine))
      (setf (database-routines database)
            (database-routines (catalog-transaction-prepare-database writer database))
            (gethash "search_path" (backend-settings *backend*)) "public, pg_catalog")
      (multiple-value-bind (statements entry)
          (parse-plpgsql-execute-statements "CALL p12_typed($1, NULL)" t)
        (let* ((query (first statements))
               (first (cached-dynamic-plpgsql-return-query-call query entry)))
          (rove:ok (= 20001 (getf (cdddr first) :routine-oid)))
          (rove:ok (eq +null+ (eval-expr (first (third first)) nil)))
          (setf *query-parameter-values* (vector 71))
          (let ((hit (cached-dynamic-plpgsql-return-query-call query entry)))
            (rove:ok (eq first hit))
            (rove:ok (= 71 (eval-expr (first (third hit)) nil))))
          (let ((*query-parameter-types* #()) (*query-parameter-values* #()))
            (rove:ok (signals-sqlstate-p "42P02" (cached-dynamic-plpgsql-return-query-call query entry))))
          (let ((*query-parameter-types* (vector :int8)))
            (let ((wide (cached-dynamic-plpgsql-return-query-call query entry)))
              (rove:ok (= 20002 (getf (cdddr wide) :routine-oid))))
            (setf (gethash "search_path" (backend-settings *backend*)) "pg_catalog, public")
            (let ((other (cached-dynamic-plpgsql-return-query-call query entry)))
              (rove:ok (= 20003 (getf (cdddr other) :routine-oid)))))
          (multiple-value-bind (qualified-statements qualified-entry)
              (parse-plpgsql-execute-statements "CALL pg_catalog.p12_typed($1, NULL)" t)
            (let ((coerced (cached-dynamic-plpgsql-return-query-call (first qualified-statements)
                                                                     qualified-entry)))
              (rove:ok (= 20003 (getf (cdddr coerced) :routine-oid)))
              (rove:ok (= 71 (eval-expr (first (third coerced)) nil)))
              (rove:ok (null (plpgsql-execute-cache-entry-return-query-call-plan qualified-entry)))))
          (setf (backend-catalog-transaction *backend*) (make-catalog-transaction database))
          (rove:ok (null (cached-dynamic-plpgsql-return-query-call query entry)))))))

(rove:deftest return-query-setting-cache-follows-routine-catalogs
    (let* ((*catalog* (make-catalog :next-oid 20000))
           (*backend* (make-backend))
           (*plpgsql-loop-expressions*
             (make-plpgsql-loop-expression-cache :variables *plpgsql-variables*))
           (database (current-database))
           (writer (make-catalog-transaction database))
           (old-routines (database-routines database))
           (shadow (make-pg-routine :oid 20001 :schema "public" :name "current_setting"
                                    :argument-types '(:text) :language :sql :result-type :text))
           (query (first (parse-statements "SELECT current_setting('TimeZone')")))
           (qualified (first (parse-statements "SELECT pg_catalog.current_setting('TimeZone')"))))
      (setf (gethash "search_path" (backend-settings *backend*)) "public, pg_catalog")
      (let ((native-targets (prepare-plpgsql-return-query-setting-targets query t)))
        (rove:ok native-targets)
        (catalog-transaction-stage writer :routine (pg-routine-signature shadow) shadow)
        (setf (backend-catalog-transaction *backend*) writer)
        (rove:ok (null (prepare-plpgsql-return-query-setting-targets query t)))
        (setf (backend-catalog-transaction *backend*) nil)
        (rove:ok (eq native-targets (prepare-plpgsql-return-query-setting-targets query t)))
        (setf (database-routines database)
              (database-routines (catalog-transaction-prepare-database writer database)))
        (let ((*use-portal-routine-catalog* t))
          (setf (backend-portal-routine-catalog *backend*) old-routines)
          (rove:ok (eq native-targets (prepare-plpgsql-return-query-setting-targets query t)))
          (setf (backend-portal-routine-accept-pending-p *backend*) t)
          (rove:ok (null (prepare-plpgsql-return-query-setting-targets query t)))
          (rove:ok (not (backend-portal-routine-accept-pending-p *backend*))))
        (rove:ok (null (prepare-plpgsql-return-query-setting-targets query t))))
      (setf (database-routines database) old-routines)
      (let ((move (make-catalog-transaction database)))
        (rove:ok (prepare-plpgsql-return-query-setting-targets qualified t))
        (catalog-transaction-stage move :native-routine-namespace 2077 2200)
        (setf (database-native-routine-namespaces database)
              (database-native-routine-namespaces
               (catalog-transaction-prepare-database move database)))
        (rove:ok (null (prepare-plpgsql-return-query-setting-targets qualified t))))))

(rove:deftest test-sql-current-wal-lsn
    (let* ((*wal-end-lsn* #x123456799)
           (*wal-durable-lsn* #x123456789)
           (*wal-explicit-write-frontier* nil)
           (*wal-output-stream* nil)
           (statement (first (parse-statements "SELECT pg_current_wal_lsn()")))
           (target (first (getf statement :targets)))
           (expression (analyze-expr (getf target :expr) nil)))
      (rove:ok (and (eq (expr-type expression) :pg-lsn)
                    (= (eval-expr expression nil) #x123456789))
               "pg_current_wal_lsn returns the written position as a typed numeric LSN")
      (rove:ok (string= (value->text (eval-expr expression nil) :pg-lsn) "1/23456789")
               "pg_current_wal_lsn retains C text output")))

(rove:deftest test-truncate-parser
    (let ((statement (first (parse-statements "TRUNCATE TABLE first_rows, second_rows"))))
      (rove:ok (and (eq (getf statement :type) :truncate)
                    (equal (getf statement :tables)
                           '("first_rows" "second_rows")))
               "TRUNCATE parses an explicit table list")))

(rove:deftest test-sql-standard-routine-body-parser
    (let ((statement (first (parse-statements "CREATE FUNCTION f() RETURNS int RETURN 51"))))
      (rove:ok (equal (getf statement :sql-body) '(:return (:const 51))))
      (rove:ok (null (getf statement :options))))
  (let* ((statements (parse-statements
                      "CREATE FUNCTION f(int) RETURNS int LANGUAGE SQL BEGIN ATOMIC
                       ; SELECT CASE WHEN true THEN $1 ELSE 0 END; RETURN $1; END; SELECT 51"))
         (body (getf (first statements) :sql-body)))
    (rove:ok (equal (mapcar (lambda (item) (getf item :type)) statements)
                    '(:create-function :select)))
    (rove:ok (eq (first body) :atomic))
    (rove:ok (equal (mapcar (lambda (item) (getf item :type)) (second body))
                    '(:select :return))))
  (let ((statement (first (parse-statements "CREATE FUNCTION f() RETURNS int BEGIN ATOMIC END"))))
    (rove:ok (equal (getf statement :sql-body) '(:atomic nil))))
  (let ((statement (first (parse-statements "CREATE FUNCTION f() RETURNS int LANGUAGE SQL AS 'SELECT 51'"))))
    (rove:ok (null (getf statement :sql-body)))
    (rove:ok (equal (cdr (assoc :source (getf statement :options))) "SELECT 51"))))

(rove:deftest test-sql-standard-routine-body-nesting-limit
    (let ((nested (with-output-to-string (stream)
                    (dotimes (index 65)
                      (write-string "CREATE FUNCTION f() RETURNS integer BEGIN ATOMIC " stream))
                    (write-string "SELECT 1; " stream)
                    (dotimes (index 65)
                      (write-string "END; " stream)))))
      (rove:ok (signals-sqlstate-p "54001" (parse-statements nested))))
  (rove:ok (eq :select (getf (first (parse-statements "SELECT 1")) :type))))

(rove:deftest projected-top-n-retains-hidden-keys-across-spill
    (let ((*query-temp-directory* (uiop:temporary-directory))
          (rows (list (cons #(4) #(3)) (cons #(5) #(1)) (cons #(6) #(1))
                      (cons #(7) #(1)) (cons #(8) #(0)))))
      (dolist (memory '(1 100000))
        (dolist (hidden '(nil t))
          (with-query-temp-files ()
                                 (let* ((order (if hidden '(((:col 1 :type :int4))) '(((:sort-output 1 :type :int4) . t))))
                                        (metadata (make-plan-node-metadata))
                                        (sorted (make-select-sort-iterator
                                                 (make-rove-row-iterator rows) order :limit 3 :memory-limit memory
                                                 :projected-only-p t :metadata metadata))
                                        (result nil))
                                   (unwind-protect
                                        (map-sql-iterator sorted
                                                          (lambda (row)
                                                            (rove:ok (null (cdr row)))
                                                            (push (aref (car row) 0) result)))
                                     (close-sql-iterator sorted))
                                   (rove:ok (equal (nreverse result) (if hidden '(8 5 6) '(8 7 6))))
                                   (rove:ok (member (cond ((> memory 1) :top-n-heap)
                                                          (hidden :external-merge)
                                                          (t :external-runs))
                                                    (plan-node-metadata-sort-methods metadata)))))))))

(rove:deftest projected-top-n-exchanges-borrowed-slots
    (let* ((*query-temp-directory* (uiop:temporary-directory))
           (table (make-pg-class :oid 91011 :name "top_slots"
                                 :columns (vector (make-pg-column :type :int4)
                                                  (make-pg-column :type :int4))))
           (relations (list (list :table table :width 2 :path (make-select-scan-path)
                                  :row-source (lambda () (list #(1 5) #(2 2) #(3 9) #(4 9) #(5 8) #(6 0))))))
           (project '(:project ((:expr (:col 2 :type :int4)) (:expr (:col 1 :type :int4))
                                (:expr (:col 2 :type :int4))) (:seq-scan 0 91011)))
           (order '(((:sort-output 1 :type :int4) . t))))
      (rove:ok (null (projected-top-n-scratch project relations '(((:col 1 :type :int4))))))
      (dolist (memory '(1 100000))
        (with-query-temp-files ()
                               (multiple-value-bind (input scratch) (make-top-n-input-iterator project relations order t)
                                 (rove:ok scratch)
                                 (let ((sorted (make-select-sort-iterator input order :limit 3 :memory-limit memory
                                                                                      :scratch scratch :projected-only-p t))
                                       (rows nil))
                                   (unwind-protect
                                        (map-sql-iterator sorted (lambda (row) (push (coerce (car row) 'list) rows)))
                                     (close-sql-iterator sorted))
                                   (rove:ok (equal '((9 3 9) (9 4 9) (8 5 8)) (nreverse rows)))))))))

(rove:deftest top-n-spill-charge-matches-serialized-item-estimate
    (dolist (sequence '(0 256 65536))
      (dolist (row (list #()
                         (vector "payload" -9)
                         (cons #() #())
                         (cons #(1) #("payload" -9))
                         (let ((values (vector "payload" -9))) (cons values values))
                         (list #(1) #("payload" -9))))
        (dolist (presence (list nil #(1 2)))
          (dolist (origins (list nil #(nil nil)))
            (let ((item (make-select-top-n-item
                         :sequence sequence :keys #("key" 4) :row row
                         :presence presence :origins origins)))
              (when (simple-vector-p row)
                (rove:ok (= (projected-top-n-item-size item)
                            (query-spill-record-size (projected-top-n-item item)))))
              (rove:ok (= (top-n-spill-item-size item)
                          (query-spill-record-size (top-n-spill-item item))))))))))

(rove:deftest fixed-top-n-bound-covers-full-width-and-null-rows
    (let* ((columns (vector (make-pg-column :type :int8) (make-pg-column :type :uuid)))
           (limit (top-n-item-size-bound columns 1))
           (uuid (sql-uuid-input "ffffffff-ffff-ffff-ffff-ffffffffffff")))
      (dolist (integer (list +null+ (- (ash 1 63)) (1- (ash 1 63))))
        (dolist (key (list +null+ uuid))
          (let* ((row (vector integer key))
                 (item (make-select-top-n-item :row (cons row row)
                                               :keys (vector key)
                                               :sequence #xffffffffffffffff
                                               :presence (vector most-positive-fixnum))))
            (rove:ok (<= (top-n-spill-item-size item) limit)))))
      (rove:ok (null (top-n-item-size-bound columns 2)))
      (rove:ok (null (top-n-item-size-bound (vector (make-pg-column :type :varchar)) 0)))))

(rove:deftest top-n-scratch-key-lifetime
    (dolist (type '(:uuid :varchar :text))
      (let* ((uuid-p (eq type :uuid))
             (tail-p (eq type :text))
             (prefix (vector (make-pg-column :type :int4) (make-pg-column :type type)))
             (columns (if tail-p prefix (concatenate 'vector prefix (vector (make-pg-column :type :int4)))))
             (keys (if uuid-p
                       (loop for i from 1 to 4
                             collect (sql-uuid-input (format nil "01234567-89ab-cdef-0123-~12,'0d" i)))
                       (list "aaaa" "bbbb" "cccc" "dddd")))
             (snapshot (make-snapshot-struct :xmin 3 :xmax 10 :xip nil :curcid 1))
             (page (page-init (make-page)))
             (cutoff (make-top-n-key-cutoff :slot 1 :descending-p t))
             (scratch (cons (make-array (length columns)) cutoff))
             (reuse (top-n-reusable-key columns scratch))
             (layout (when uuid-p (make-scan-fixed-layout columns scratch reuse)))
             (canonical (make-canonical-heap-row-reader columns nil :varlena-only-p t :reuse-key reuse))
             (order (list (cons (list :sort-output 2 :type type) t)))
             (collector (make-select-top-n-collector 1 order)))
        (loop for key in keys for i from 1
              for row = (if tail-p (vector i key) (vector i key i))
              do (page-add-item page (form-heap-tuple row columns +frozen-xid+ 0 0 0 0)))
        (let* ((reader (make-visible-heap-page-reader
                        page columns snapshot (if uuid-p :fixed :inline) layout
                        nil nil nil nil nil scratch nil nil nil nil nil nil nil canonical reuse))
               (first (funcall reader))
               (evicted-key (aref first 1)))
          (offer-select-top-n-row collector first scratch)
          (offer-select-top-n-row collector (funcall reader) scratch)
          (let ((candidate (funcall reader)))
            (rove:ok (eq evicted-key (aref candidate 1)))
            (rove:ok (equalp (third keys) evicted-key))
            (rove:ok (equalp (second keys) (top-n-key-cutoff-value cutoff)))
            (let ((buffered (copy-seq candidate)))
              (setf (top-n-key-cutoff-value cutoff) nil)
              (rove:ok (equalp (fourth keys) (aref (funcall reader) 1)))
              (rove:ok (equalp (third keys) (aref buffered 1))))))
        (setf (pg-column-missing-value (aref columns 1)) (first keys))
        (rove:ok (null (top-n-reusable-key columns scratch))))))

(rove:deftest top-n-bounded-varchar-charge-covers-wide-characters
    (let* ((column (make-pg-column :type :varchar :typmod (sql-varchar-typmod 127)))
           (columns (vector column (make-pg-column :type :uuid)))
           (limit (top-n-item-size-bound columns 0))
           (uuid (sql-uuid-input "ffffffff-ffff-ffff-ffff-ffffffffffff")))
      (dolist (key (list +null+ (make-string 127 :initial-element #\猫)
                         (make-string 127 :element-type 'base-char :initial-element #\x)))
        (let ((item (make-select-top-n-item :row (vector key uuid) :keys (vector key)
                                            :sequence #xffffffffffffffff
                                            :presence (vector most-positive-fixnum))))
          (rove:ok (<= (top-n-spill-item-size item) limit))))
      ;; A restored missing datum is already cooked. Its retained size
      ;; must be covered even if the current typmod would reject it.
      (let* ((missing (make-string 256 :initial-element #\猫))
             (item (make-select-top-n-item :row (vector missing uuid) :keys (vector missing)
                                           :sequence 1 :presence #(1))))
        (setf (pg-column-missing-value column) missing)
        (rove:ok (< limit (top-n-spill-item-size item)))
        (rove:ok (<= (top-n-spill-item-size item) (top-n-item-size-bound columns 0))))
      (setf (pg-column-typmod column) -1)
      (rove:ok (null (top-n-item-size-bound columns 0)))))

(rove:deftest top-n-owns-retained-rows-from-reusable-scan
    (let* ((collector (make-select-top-n-collector 2 (list (cons '(:sort-output 1) nil))))
           (first-row (vector 0 0))
           (scratch (list first-row)))
      (dolist (key '(4 2 1 3))
        (let ((row (car scratch)))
          (setf (svref row 0) key
                (svref row 1) (* 10 key))
          (offer-select-top-n-row collector row scratch)))
      (rove:ok (eq first-row (car scratch)) "The first admitted row returns to the scanner after eviction")
      (fill (car scratch) -1)
      (rove:ok (equalp (list #(1 10) #(2 20)) (select-top-n-collector-rows collector)))))

(rove:deftest top-n-text-cutoff-rejects-only-comparable-inline-keys
    (let* ((columns (vector (make-pg-column :type :int4)
                            (make-pg-column :type :varchar)))
           (key (make-array 4 :element-type 'base-char :initial-contents "beta"))
           (ascending (make-top-n-key-cutoff :slot 1 :value key))
           (descending (make-top-n-key-cutoff :slot 1 :value key :descending-p t))
           (reject-ascending (make-top-n-text-rejector columns ascending))
           (reject-descending (make-top-n-text-rejector columns descending)))
      (flet ((rejects (predicate value)
               (let ((bytes (form-heap-tuple (vector 1 value) columns 1 0 0 0 1)))
                 (funcall predicate bytes 0 (length bytes)
                          (page-u16 bytes +heap-tuple-infomask-off+)))))
        (rove:ok (not (rejects reject-ascending "bet")))
        (rove:ok (rejects reject-ascending "beta"))
        (rove:ok (rejects reject-ascending "beta-plus"))
        (rove:ok (rejects reject-descending "bet"))
        (rove:ok (rejects reject-descending "beta"))
        (rove:ok (not (rejects reject-descending "beta-plus")))
        (rove:ok (not (rejects reject-ascending "βeta")))
        (rove:ok (not (rejects reject-ascending +null+)))
        (setf (top-n-key-cutoff-value ascending) nil)
        (rove:ok (not (rejects reject-ascending "beta-plus"))))))

(rove:deftest top-n-uuid-cutoff-rejects-only-comparable-fixed-keys
    (let* ((columns (vector (make-pg-column :type :int4)
                            (make-pg-column :type :uuid)))
           (layout (make-fixed-heap-row-layout columns))
           (key (sql-uuid-input "01234567-89ab-cdef-0123-456789abcdef"))
           (cutoff (make-top-n-key-cutoff :slot 1 :descending-p t :value key))
           (reject-row (make-top-n-uuid-rejector columns layout cutoff))
           (ascending (make-top-n-uuid-rejector
                       columns layout
                       (make-top-n-key-cutoff :slot 1 :value
                                              (sql-uuid-input "7fffffff-89ab-cdef-0123-456789abcdef")))))
      (flet ((rejects (value &optional (predicate reject-row))
               (let ((bytes (form-heap-tuple (vector 1 value) columns 1 0 0 0 1)))
                 (funcall predicate bytes 0 (length bytes)
                          (page-u16 bytes +heap-tuple-infomask-off+)))))
        (rove:ok (rejects key))
        (rove:ok (rejects (sql-uuid-input "01234567-89ab-cdef-0123-456789abcdee")))
        (rove:ok (not (rejects (sql-uuid-input "01234567-89ab-cdef-0123-456789abcdf0"))))
        (rove:ok (not (rejects +null+)))
        (rove:ok (rejects (sql-uuid-input "80000000-89ab-cdef-0123-456789abcdef") ascending))
        (rove:ok (not (rejects (sql-uuid-input "7ffffffe-89ab-cdef-0123-456789abcdef") ascending)))
        (setf (top-n-key-cutoff-value cutoff) nil)
        (rove:ok (not (rejects key))))))

(rove:deftest uuid-span-order-matches-octet-order
    (let* ((uuid (sql-uuid-input "80808080-8080-8080-8080-808080808080"))
           (literal (sql-uuid-bytes uuid))
           (page (make-array 32 :element-type '(unsigned-byte 8)))
           (ordinary (make-octet-span-comparison literal #'signum))
           (fixed (make-uuid-span-comparison literal #'signum)))
      (dolist (start '(0 1 4 7 8))
        (let ((end (+ start +sql-uuid-size+)))
          (replace page literal :start1 start)
          (rove:ok (zerop (funcall fixed page start end)))
          (dotimes (index +sql-uuid-size+)
            (dolist (octet '(0 127 129 255))
              (setf (aref page (+ start index)) octet)
              (rove:ok (= (funcall fixed page start end)
                          (funcall ordinary page start end))))
            (setf (aref page (+ start index)) #x80))))))

(rove:deftest top-n-page-cutoff-retries-after-passing-rows
    (let* ((reject nil)
           (checks 0)
           (predicate (make-adaptive-page-rejector
                       (lambda (page start limit infomask)
                         (declare (ignore page start limit infomask))
                         (incf checks)
                         (values reject t)))))
      (flet ((pull () (multiple-value-list (funcall predicate nil 0 0 0))))
        (rove:ok (loop repeat 8 always (equal (pull) '(nil nil))))
        (setf reject t)
        (rove:ok (loop repeat 64 always (equal (pull) '(nil nil))))
        (rove:ok (= checks 8))
        (rove:ok (equal (pull) '(nil t)))
        (rove:ok (= checks 9)))))

(rove:deftest test-select-top-n-collector
    (let* ((order (list (cons '(:col 1) nil)))
           (collector (make-select-top-n-collector 3 order))
           (input '((5 . :five)
                    (1 . :one-a)
                    (3 . :three)
                    (1 . :one-b)
                    (2 . :two)
                    (0 . :zero)
                    (1 . :one-c))))
      (let ((large-bound (make-select-top-n-collector 1000000000 order)))
        (rove:ok (= (array-dimension (select-top-n-collector-heap large-bound) 0) 32)
                 "ordered LIMIT does not preallocate its full row bound"))
      (dolist (entry input)
        (offer-select-top-n-row
         collector (cons (vector (cdr entry)) (vector (car entry))))
        (rove:ok (<= (length (select-top-n-collector-heap collector)) 3)
                 "ordered LIMIT retains no more than its row bound"))
      (rove:ok (equal (mapcar (lambda (row) (aref (car row) 0))
                              (select-top-n-collector-rows collector))
                      '(:zero :one-a :one-b))
               "ordered LIMIT returns the best rows and preserves ties in input order"))
  (let* ((order (list (cons '(:col 1) nil)))
         (collector (make-select-top-n-collector 40 order)))
    (loop for value from 40 downto 1
          do (offer-select-top-n-row collector
                                     (cons (vector value) (vector value))))
    (rove:ok (= (length (select-top-n-collector-heap collector)) 40)
             "ordered LIMIT grows its heap as candidates arrive")
    (rove:ok (<= (array-dimension (select-top-n-collector-heap collector) 0) 40)
             "ordered LIMIT caps heap capacity at its row bound")
    (rove:ok (equal (mapcar (lambda (row) (aref (car row) 0))
                            (select-top-n-collector-rows collector))
                    (loop for value from 1 to 40 collect value))
             "ordered LIMIT returns the sorted rows after growing its heap"))
  (let* ((order (list (cons '(:col 1) nil)
                      (cons '(:col 2) t)))
         (collector (make-select-top-n-collector 3 order)))
    (dolist (entry '((1 20 :one-20-a)
                     (1 10 :one-10)
                     (2 99 :two-99)
                     (1 20 :one-20-b)))
      (offer-select-top-n-row
       collector
       (cons (vector (third entry))
             (vector (first entry) (second entry)))))
    (rove:ok (equal (mapcar (lambda (row) (aref (car row) 0))
                            (select-top-n-collector-rows collector))
                    '(:one-20-a :one-20-b :one-10))
             "ordered LIMIT supports mixed directions across multiple keys"))
  (let* ((order (list (cons '(:col 1) t)))
         (collector (make-select-top-n-collector 1 order)))
    (dolist (entry (list (cons 1 :one) (cons +null+ :null) (cons 2 :two)))
      (offer-select-top-n-row
       collector (cons (vector (cdr entry)) (vector (car entry)))))
    (rove:ok (equal (mapcar (lambda (row) (aref (car row) 0))
                            (select-top-n-collector-rows collector))
                    '(:null))
             "ordered LIMIT follows DESC NULL ordering")))

(rove:deftest test-using-join-output-metadata
    (let* ((left (make-select-column
                  :name "k" :expr '(:col 1 :type :varchar :typmod 9
                                    :table-oid 11 :attnum 1)
                  :type :varchar :typmod 9 :table-oid 11 :attnum 1))
           (right (make-select-column
                   :name "k" :expr '(:col 1 :type :varchar :typmod 24
                                     :table-oid 22 :attnum 1)
                   :type :varchar :typmod 24 :table-oid 22 :attnum 1))
           (pair (list :left left :right right :type :varchar
                       :typmod (common-using-typmod left right :varchar)))
           (right-output (using-output-column "k" pair :right))
           (full-output (using-output-column "k" pair :full))
           (right-explicit-target
             (analyze-target (list :expr '(:column "k"))
                             (make-select-scope :columns (list right-output))))
           (same-right
             (make-select-column
              :name "k" :expr '(:col 1 :type :varchar :typmod 24
                                :table-oid 22 :attnum 1)
              :type :varchar :typmod 24 :table-oid 22 :attnum 1))
           (same-pair (list :left same-right :right same-right :type :varchar
                            :typmod (common-using-typmod same-right same-right
                                                         :varchar)))
           (same-right-output (using-output-column "k" same-pair :right))
           (same-explicit-target
             (analyze-target (list :expr '(:column "k"))
                             (make-select-scope
                              :columns (list same-right-output))))
           (right-result (target->result-column
                          (select-column-target right-output)))
           (right-explicit-result (target->result-column right-explicit-target))
           (full-result (target->result-column
                         (select-column-target full-output))))
      (rove:ok (= -1 (select-column-typmod right-output))
               "RIGHT USING reports the common typmod for differing inputs")
      (rove:ok (= -1 (result-column-typmod right-result))
               "RIGHT USING protocol metadata carries the common typmod")
      (rove:ok (= -1 (result-column-typmod right-explicit-result))
               "explicit RIGHT USING target carries the common typmod")
      (rove:ok (= 0 (getf right-explicit-target :table-oid))
               "relabelled RIGHT USING target has no base-column origin")
      (rove:ok (= 22 (getf same-explicit-target :table-oid))
               "unrelabelled RIGHT USING target retains its base-column origin")
      (rove:ok (= -1 (result-column-typmod full-result))
               "FULL USING protocol metadata carries the common typmod")
      (let* ((left-int (make-select-column
                        :name "n" :expr '(:col 1 :type :int4 :typmod -1
                                          :table-oid 31 :attnum 1)
                        :type :int4 :typmod -1 :table-oid 31 :attnum 1))
             (right-int (make-select-column
                         :name "n" :expr '(:col 1 :type :int8 :typmod -1
                                           :table-oid 32 :attnum 1)
                         :type :int8 :typmod -1 :table-oid 32 :attnum 1))
             (int-pair (list :left left-int :right right-int
                             :type (common-using-type :int4 :int8 "n")
                             :typmod -1))
             (right-int-output (using-output-column "n" int-pair :right))
             (explicit-int-target
               (analyze-target (list :expr '(:column "n"))
                               (make-select-scope
                                :columns (list right-int-output))))
             (int-result (target->result-column explicit-int-target)))
        (rove:ok (eq :int8 (getf explicit-int-target :type))
                 "explicit USING target is promoted to the common integer type")
        (rove:ok (= +int8oid+ (result-column-type-oid int-result))
                 "promoted USING protocol metadata reports bigint"))))

(rove:deftest test-error-cleanup-and-fatal-rethrow
    (let* ((fatal (make-condition 'pg-error :severity "FATAL"
                                            :sqlstate "XX000" :message "test fatal"))
           (cleanup-count 0)
           (caught nil))
      (handler-case
          (with-error-cleanup (condition (incf cleanup-count))
            (error fatal))
        (pg-error (condition)
          (setf caught condition)))
      (rove:ok (= cleanup-count 1) "error cleanup runs before rethrow")
      (rove:ok (eq caught fatal) "error cleanup re-signals the original condition"))
  (let* ((original (make-condition 'pg-error :severity "ERROR"
                                             :sqlstate "XX000"
                                             :message "original error"))
         (caught nil))
    (handler-case
        (with-error-cleanup (condition (error "injected cleanup failure"))
          (error original))
      (pg-error (condition) (setf caught condition)))
    (rove:ok (eq caught original)
             "cleanup failure does not replace the original condition"))
  (let* ((fatal (make-condition 'pg-error :severity "FATAL"
                                          :sqlstate "XX000" :message "test fatal"))
         (handler-ran nil)
         (caught nil))
    (handler-case
        (handler-case-nonfatal
         (error fatal)
         (condition
          (setf handler-ran (typep condition 'error))))
      (pg-error (condition)
        (setf caught condition)))
    (rove:ok (not handler-ran) "nonfatal handler skips FATAL errors")
    (rove:ok (eq caught fatal) "nonfatal handler re-signals the original FATAL"))
  (rove:ok (eq :handled
               (handler-case-nonfatal
                (error "test nonfatal")
                (condition
                 (if (typep condition 'error) :handled :unexpected))))
           "nonfatal handler handles ordinary errors"))

(rove:deftest test-statement-statistics-startup-settings
    (let ((*statement-statistics-store* nil)
          (settings (startup-default-settings "/test")))
      (initialize-statement-statistics settings)
      (rove:ok (null *statement-statistics-store*))
      (setf (gethash "pg_stat_statements.enabled" settings) (list :value t)
            (gethash "pg_stat_statements.max" settings) (list :value 3)
            (gethash "pg_stat_statements.max_text_bytes" settings) (list :value 19))
      (initialize-statement-statistics settings)
      (rove:ok (= 3 (reduce #'+ *statement-statistics-store*
                            :key #'statement-statistics-shard-capacity)))
      (rove:ok (= 19 (reduce #'+ *statement-statistics-store*
                             :key #'statement-statistics-shard-text-budget)))))

(rove:deftest test-statement-statistics-session-track
    (let ((*statement-statistics-store* (make-statement-statistics-store 2 0))
          (*catalog* nil)
          (*backend* (make-backend :startup-user "postgres"))
          (setting "pg_stat_statements.track"))
      (rove:ok (string= "top" (session-extra-setting-value setting)))
      (session-set-extra-setting setting "NONE")
      (rove:ok (string= "none" (session-extra-setting-value setting)))
      (let ((condition (handler-case (progn (session-set-extra-setting setting "invalid") nil)
                         (pg-error (error) error))))
        (rove:ok (and condition (string= "22023" (pg-error-sqlstate condition)))))
      (rove:ok (string= "none" (session-extra-setting-value setting)))
      (session-set-extra-setting setting :default)
      (rove:ok (string= "top" (session-extra-setting-value setting)))
      (let* ((*backend* (make-backend :startup-user "reporter"))
             (condition (handler-case (progn (session-set-extra-setting setting "none") nil)
                          (pg-error (error) error))))
        (rove:ok (and condition (string= "42501" (pg-error-sqlstate condition)))))))

(rove:deftest test-sql-activity-view-row
    (let ((backend (make-backend :startup-user "postgres" :pid 42 :database-oid 5
                                 :activity-backend-start 946684800000001
                                 :client-hostname (copy-seq "test.example")
                                 :activity-starting-p t))
          (address (make-array 4 :element-type '(unsigned-byte 8)
                                 :initial-contents '(127 0 0 1)))
          (*catalog* nil)
          (*active-xid-backends* (make-hash-table :test #'eql))
          (query (make-string 1100 :initial-element #\x)))
      (rove:ok (string= "starting" (aref (sql-activity-view-row backend nil +bootstrap-role-oid+ nil nil) 16)))
      (finish-backend-activity-startup backend)
      (let ((row (sql-activity-view-row backend nil +bootstrap-role-oid+ nil nil)))
        (rove:ok (string= "idle" (aref row 16)))
        (rove:ok (integerp (aref row 13))))
      (setf (backend-xid backend) (+ +xid-cycle+ 42)
            (gethash (backend-xid backend) *active-xid-backends*) backend)
      (unwind-protect
           (progn
             (begin-backend-query-execution backend)
             (publish-backend-activity-query backend query :queryid 123)
             (setf (char query 0) #\y)
             (setf (backend-application-name backend) (copy-seq "test client"))
             (with-backend-wait-state (backend backend-activity-wait-event :relation)
               (catch 'interrupted
                 (with-backend-wait-state (backend backend-activity-wait-event :transactionid)
                   (let ((row (sql-activity-view-row backend address +bootstrap-role-oid+ nil nil 54321))
                         (hidden (sql-activity-view-row backend address 4000 nil nil 54321 (+ +xid-cycle+ 21))))
                     (rove:ok (= 5 (aref hidden 0)))
                     (rove:ok (= 42 (aref hidden 17)))
                     (rove:ok (= 21 (aref hidden 18)))
                     (rove:ok (string= "postgres" (aref hidden 1)))
                     (multiple-value-bind (octets prefix) (sql-inet-parts (aref row 7))
                       (rove:ok (equalp address octets))
                       (rove:ok (= 32 prefix)))
                     (rove:ok (eq +null+ (aref hidden 7)))
                     (rove:ok (string= "test.example" (aref row 8)))
                     (rove:ok (eq +null+ (aref hidden 8)))
                     (rove:ok (= 54321 (aref row 9)))
                     (rove:ok (eq +null+ (aref hidden 9)))
                     (rove:ok (= 1 (aref row 10)))
                     (rove:ok (eq +null+ (aref hidden 10)))
                     (rove:ok (string= "Lock" (aref row 14)))
                     (rove:ok (string= "transactionid" (aref row 15)))
                     (rove:ok (string= "active" (aref row 16)))
                     (rove:ok (= 123 (aref row 19)))
                     (rove:ok (= 1024 (length (aref row 20))))
                     (setf (char (aref row 20) 0) #\z
                           (char (aref row 6) 0) #\z)
                     (let ((next (sql-activity-view-row backend address +bootstrap-role-oid+ nil nil 54321)))
                       (rove:ok (char= #\x (char (aref next 20) 0)))
                       (rove:ok (string= "test client" (aref next 6))))
                     (rove:ok (eq +null+ (aref hidden 15)))
                     (rove:ok (eq +null+ (aref hidden 19)))
                     (rove:ok (string= "<insufficient privilege>" (aref hidden 20))))
                   (throw 'interrupted nil)))
               (rove:ok (eq :relation (backend-activity-wait-event backend)))
               (let ((*backend* backend))
                 (call-with-backend-io-wait
                  :data-file-read
                  (lambda ()
                    (let ((row (sql-activity-view-row backend address +bootstrap-role-oid+ nil nil 54321)))
                      (rove:ok (string= "IO" (aref row 14)))
                      (rove:ok (string= "DataFileRead" (aref row 15)))))))
               (rove:ok (eq :relation (backend-activity-wait-event backend)))))
        (end-backend-query-execution backend))
      (remhash (backend-xid backend) *active-xid-backends*)
      (let ((row (sql-activity-view-row backend address +bootstrap-role-oid+ nil nil 54321)))
        (rove:ok (eq +null+ (aref row 17)))
        (rove:ok (string= "idle" (aref row 16)))
        (rove:ok (eq +null+ (aref row 15)))
        (rove:ok (>= (aref row 13) (aref row 12))))))

(rove:deftest activity-details-follow-inherited-role-privileges
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :startup-user "observer"))
           (*backend-registry* (make-hash-table))
           (*backend-admission-classes* (make-hash-table :test #'eq))
           (*backend-client-addresses* (make-hash-table :test #'eq))
           (*backend-client-ports* (make-hash-table :test #'eq))
           (*active-xid-backends* (make-hash-table :test #'eql))
           (owner (make-backend :startup-user "owner" :pid 42 :database-oid 5))
           (observer (make-pg-role :oid 10001 :name "observer"))
           (roles (catalog-roles *catalog*)))
      (setf (gethash "owner" roles) (make-pg-role :oid 10002 :name "owner")
            (gethash "observer" roles) observer
            (gethash 42 *backend-registry*) owner
            (gethash owner *backend-admission-classes*) :ordinary
            (gethash owner *backend-client-ports*) 54321
            (backend-activity-query owner) "SELECT 42"
            (backend-replication-mode owner) :physical)
      (flet ((check (memberships expected-port expected-query expected-backend-type)
               (setf (pg-role-memberships observer) memberships)
               (let* ((view (first (sql-activity-view-rows)))
                      (direct (first (sql-activity-snapshot-rows 42 #'sql-native-activity-row))))
                 (rove:ok (eql expected-port (aref view 9)))
                 (rove:ok (eql expected-port (aref direct 14)))
                 (rove:ok (equal expected-query (aref view 20)))
                 (rove:ok (equal expected-query (aref direct 5)))
                 (rove:ok (equal expected-backend-type (aref view 21)))
                 (rove:ok (equal expected-backend-type (aref direct 17))))))
        (check nil +null+ "<insufficient privilege>" +null+)
        (check '((11000 10002 10001 10 nil nil t)) +null+ "<insufficient privilege>" +null+)
        (check '((11000 10002 10001 10 nil t nil)) 54321 "SELECT 42" "walsender")
        (check '((11001 3373 10001 10 nil nil t)) +null+ "<insufficient privilege>" +null+)
        (check '((11001 3373 10001 10 nil t nil)) 54321 "SELECT 42" "walsender"))))

(rove:deftest activity-snapshot-xmins-by-backend
    (let ((backend (make-backend))
          (other (make-backend))
          (*active-snapshot-set* (make-hash-table :test #'eq)))
      (setf (gethash (make-snapshot-struct :xmin (+ +xid-cycle+ 7)) *active-snapshot-set*) backend
            (gethash (make-snapshot-struct :xmin (- +xid-cycle+ 1)) *active-snapshot-set*) backend
            (gethash (make-snapshot-struct :xmin 23) *active-snapshot-set*) other
            (gethash (make-snapshot-struct :xmin 3) *active-snapshot-set*) t)
      (let ((xmins (active-snapshot-xmins-by-backend)))
        (rove:ok (= 2 (hash-table-count xmins)))
        (rove:ok (= (- +xid-cycle+ 1) (gethash backend xmins)))
        (rove:ok (= 23 (gethash other xmins))))))

(rove:deftest test-sql-statement-statistics-rows
    (let ((*statement-statistics-store* (make-statement-statistics-store 4 64 :shards 1))
          (*catalog* nil)
          (key '(10 5 t 120)))
      (store-statement-statistics-phase *statement-statistics-store* key :planning 2.0d0 0 "select $1")
      (store-statement-statistics-phase *statement-statistics-store* key :execution 4.0d0 3 nil
                                        (make-statement-resource-usage :relation-reads 2
                                                                       :wal-records 1 :wal-bytes 32))
      (let* ((*backend* (make-backend :startup-user "postgres"))
             (row (first (sql-statement-statistics-rows))))
        (rove:ok (= 54 (length row)))
        (rove:ok (equalp (subseq row 0 18)
                         #(10 5 t 120 "select $1" 1 2.0d0 2.0d0 2.0d0 2.0d0 0.0d0
                           1 4.0d0 4.0d0 4.0d0 4.0d0 0.0d0 3)))
        (rove:ok (every (lambda (value) (eq value +null+)) (subseq row 18 52)))
        (rove:ok (and (integerp (aref row 52)) (= (aref row 52) (aref row 53)))))
      (let ((*backend* (make-backend :startup-user "postgres")))
        (rove:ok (equalp (sql-statement-statistics-resource-rows)
                         (list #(10 5 t 120 2 0 0 0 0 1 32 0 0)))))
      (let* ((*backend* (make-backend :startup-user "reporter"))
             (row (first (sql-statement-statistics-rows))))
        (rove:ok (eq +null+ (aref row 3)))
        (rove:ok (string= "<insufficient privilege>" (aref row 4)))
        (rove:ok (= 3 (aref row 17))))))

(rove:deftest plpgsql-integer-evaluators-preserve-result-type
    (let* ((variable (make-plpgsql-variable :name "n" :type :int4))
           (*plpgsql-variables* (list variable))
           (arithmetic '(:binop "+" (:column "n") (:const 1)))
           (condition '(:binop ">" (:column "n") (:const 1))))
      (dolist (routine (list nil (make-pg-routine)))
        (let* ((*plpgsql-routine* routine)
               (value-evaluator (prepare-plpgsql-integer-expression arithmetic nil))
               (condition-evaluator (prepare-plpgsql-integer-expression condition t)))
          (setf (plpgsql-variable-value variable) +null+)
          (rove:ok (equal (list +null+ :int4)
                          (multiple-value-list (funcall value-evaluator))))
          (rove:ok (equal (list +null+ :bool)
                          (multiple-value-list (funcall condition-evaluator))))
          (setf (plpgsql-variable-value variable) 2)
          (rove:ok (equal '(3 :int4)
                          (multiple-value-list (funcall value-evaluator))))
          (rove:ok (equal '(t :bool)
                          (multiple-value-list (funcall condition-evaluator))))
          (when routine
            (rove:ok (equal '(3 :int4 t)
                            (multiple-value-list
                             (eval-transient-plpgsql-integer-expression arithmetic nil)))))))))

(rove:deftest test-stored-routine-owner-permissions
    (let* ((*catalog* (make-catalog :roles (make-hash-table :test #'equal)))
           (*backend* (make-backend :startup-user "routine_owner"))
           (routine (make-pg-routine :oid 17000 :name "routine_probe" :owner "routine_owner")))
      (setf (gethash "routine_owner" (catalog-roles *catalog*))
            (make-pg-role :oid 17001 :name "routine_owner"))
      (flet ((denial (owner)
               (handler-case (progn (stage-routine-owner nil routine owner) nil)
                 (pg-error (condition)
                   (list (pg-error-sqlstate condition) (pg-error-message condition))))))
        (rove:ok (null (denial "routine_owner")))
        (rove:ok (equal '("42501" "must be able to SET ROLE \"another_role\"") (denial "another_role")))
        (setf (backend-startup-user *backend*) "other_actor"
              (gethash "other_actor" (catalog-roles *catalog*))
              (make-pg-role :oid 17002 :name "other_actor"))
        (rove:ok (null (denial "routine_owner")))
        (rove:ok (equal '("42501" "must be owner of function routine_probe") (denial "other_actor"))))
      (let ((role (make-pg-role :oid 17002 :name "other_actor" :superuser-p t)))
        (setf (gethash (pg-role-name role) (catalog-roles *catalog*)) role)
        (rove:ok (null (check-routine-owner routine))))))

(rove:deftest test-native-routine-drop-uses-role-identity
    (let* ((*catalog* (make-catalog :roles (make-hash-table :test #'equal)))
           (*backend* (make-backend :startup-user "drop_actor"))
           (transaction (make-catalog-transaction (current-database)))
           (role (make-pg-role :oid 17001 :name "drop_actor")))
      (setf (gethash "drop_actor" (catalog-roles *catalog*)) role)
      (flet ((denial (name types routine-p)
               (handler-case
                   (progn
                     (collect-sql-routines-to-drop
                      transaction
                      (list :routine-p routine-p :signatures (list (list name t types)))
                      (lambda (&rest args) (error "Unexpected missing target ~s" args)))
                     nil)
                 (pg-error (condition)
                   (list (pg-error-sqlstate condition) (pg-error-message condition))))))
        (rove:ok (equal '("42501" "must be owner of routine pg_backend_pid")
                        (denial "pg_backend_pid" nil t)))
        (rove:ok (equal '("42809" "\"sum\" is an aggregate function")
                        (denial "sum" '(:int4) nil)))
        (setf (pg-role-superuser-p role) t)
        (rove:ok (equal '("2BP01" "cannot drop function pg_backend_pid() because it is required by the database system")
                        (denial "pg_backend_pid" nil t)))
        (rove:ok (equal '("2BP01" "cannot drop function sum(integer) because it is required by the database system")
                        (denial "sum" '(:int4) t))))))

(rove:deftest test-sql-statement-statistics-reset
    (let ((*statement-statistics-store* (make-statement-statistics-store 2 0))
          (*catalog* nil))
      (store-statement-statistics-phase *statement-statistics-store* '(10 5 t 120)
                                        :execution 4.0d0 3 nil)
      (let ((*backend* (make-backend :startup-user "reporter")))
        (let ((condition (handler-case (progn (sql-statement-statistics-reset) nil)
                           (pg-error (error) error))))
          (rove:ok (and condition (string= (pg-error-sqlstate condition) "42501"))))
        (rove:ok (= 1 (length (sql-statement-statistics-rows)))))
      (let ((*backend* (make-backend :startup-user "postgres")))
        (let ((reset-time (sql-statement-statistics-reset)))
          (rove:ok (integerp reset-time))
          (rove:ok (equalp (list (vector 0 reset-time)) (sql-statement-statistics-info-rows))))
        (rove:ok (null (sql-statement-statistics-rows))))))

(rove:deftest test-statement-statistics-store
    (let* ((store (make-statement-statistics-store 2 8 :shards 1))
           (first '(1 2 t 3))
           (second '(1 2 t 4))
           (third '(1 2 t 5)))
      (store-statement-statistics-phase store first :planning 2.0d0 0 "a")
      (dolist (elapsed '(3.0d0 1.0d0 5.0d0))
        (store-statement-statistics-phase store first :execution elapsed 1 "a"))
      (let* ((entry (first (snapshot-statement-statistics store)))
             (timing (statement-statistics-entry-execution entry)))
        (rove:ok (= 3 (statement-statistics-entry-rows entry)))
        (rove:ok (= 1 (statement-phase-statistics-count
                       (statement-statistics-entry-planning entry))))
        (rove:ok (= 3 (statement-phase-statistics-count timing)))
        (rove:ok (= 9.0d0 (statement-phase-statistics-total timing)))
        (rove:ok (= 1.0d0 (statement-phase-statistics-minimum timing)))
        (rove:ok (= 5.0d0 (statement-phase-statistics-maximum timing)))
        (rove:ok (= 3.0d0 (statement-phase-statistics-mean timing)))
        (rove:ok (= 8.0d0 (statement-phase-statistics-m2 timing)))
        (setf (char (statement-statistics-entry-text entry) 0) #\z)
        (rove:ok (string= "a" (statement-statistics-entry-text
                               (first (snapshot-statement-statistics store))))))
      (store-statement-statistics-phase store second :execution 1.0d0 1 "b")
      (store-statement-statistics-phase store third :execution 1.0d0 1 "too long")
      (let ((entries (snapshot-statement-statistics store)))
        (rove:ok (= 2 (length entries)))
        (rove:ok (not (find first entries :key #'statement-statistics-entry-key :test #'equal)))
        (rove:ok (null (statement-statistics-entry-text
                        (find third entries :key #'statement-statistics-entry-key :test #'equal)))))
      (rove:ok (= 1 (statement-statistics-info store)))
      (reset-statement-statistics store)
      (rove:ok (zerop (statement-statistics-info store)))
      (rove:ok (null (snapshot-statement-statistics store)))
      (store-statement-statistics-phase store first :execution 7.0d0 1 "a")
      (rove:ok (= 1 (statement-statistics-entry-rows
                     (first (snapshot-statement-statistics store)))))))

(rove:deftest test-statement-statistics-text-is-rendered-on-insertion
    (let ((store (make-statement-statistics-store 1 64 :shards 1))
          (key '(1 2 t 3))
          (renders 0))
      (flet ((record ()
               (store-statement-statistics-phase
                store key :execution 1.0d0 1
                (lambda ()
                  ;; A reset between lookup and publication must complete
                  ;; without the producer holding the shard lock.
                  (reset-statement-statistics store)
                  (incf renders)
                  "select $1"))))
        (record)
        (record)
        (rove:ok (= renders 1))
        (let ((entry (first (snapshot-statement-statistics store))))
          (rove:ok (= 2 (statement-statistics-entry-rows entry)))
          (rove:ok (string= "select $1" (statement-statistics-entry-text entry))))
        (reset-statement-statistics store)
        (record)
        (rove:ok (= renders 2))
        (rove:ok (= 1 (statement-statistics-entry-rows
                       (first (snapshot-statement-statistics store))))))))

(rove:deftest test-statement-statistics-targeted-reset
    (let* ((store (make-statement-statistics-store 3 96 :shards 1))
           (initial-reset (nth-value 1 (statement-statistics-info store)))
           (first '(1 5 t 10))
           (middle '(1 5 t 11))
           (last '(2 5 t 12)))
      (dolist (key (list first middle last))
        (store-statement-statistics-phase store key :execution 2.0d0 1 "select"))
      (reset-statement-statistics store (lambda () 100) 1 5 11 t)
      (store-statement-statistics-phase store middle :execution 6.0d0 1 nil)
      (let* ((entry (find middle (snapshot-statement-statistics store)
                          :key #'statement-statistics-entry-key :test #'equal))
             (phase (statement-statistics-entry-execution entry)))
        (rove:ok (= 2 (statement-phase-statistics-count phase)))
        (rove:ok (= 8.0d0 (statement-phase-statistics-total phase)))
        (rove:ok (= 6.0d0 (statement-phase-statistics-minimum phase)))
        (rove:ok (= 6.0d0 (statement-phase-statistics-maximum phase))))
      (reset-statement-statistics store (lambda () 110) 1 5 11)
      (let ((shard (aref store 0)))
        (rove:ok (equal last (statement-statistics-entry-key (statement-statistics-shard-newest shard))))
        (rove:ok (equal first (statement-statistics-entry-key (statement-statistics-shard-oldest shard))))
        (rove:ok (= 48 (statement-statistics-shard-text-bytes shard))))
      (rove:ok (integerp initial-reset))
      (rove:ok (= initial-reset (nth-value 1 (statement-statistics-info store))))))

(rove:deftest test-normalized-statement-text
    (let ((statements
            (parse-statements "SELECT $2, 'secret', $$private$$, 123, NULL /* comment */; SELECT 8"
                              :collect-statement-text-p t)))
      (rove:ok (equal (mapcar (lambda (ast) (getf ast :normalized-statement-text)) statements)
                      '("select $2 , $3 , $4 , $5 , $6" "select $1")))
      (rove:ok (null (getf (first (parse-statements "SELECT 8")) :normalized-statement-text))))
  (let ((statements (parse-statements "select 'secret'::varchar(8), cast(25 as numeric(4,2))"
                                      :collect-statement-text-p t)))
    (rove:ok (equal "select $1 :: varchar ( 8 ) , cast ( $2 as numeric ( 4 , 2 ) )"
                    (getf (first statements) :normalized-statement-text))))
  (let* ((name (make-string 3000 :initial-element #\x))
         (ast (first (parse-statements (format nil "SELECT 1 AS ~a" name)
                                       :collect-statement-text-p t))))
    (rove:ok (null (getf ast :normalized-statement-text)))))

(rove:deftest test-statement-fingerprint-version-one
    (let ((shape '(:select (16384) ((:col :int4 -1 0))
                   (:binop :bool -1 "=" (:col :int4 -1 0) (:const :int4 -1)) nil nil)))
      (rove:ok (= 1 +statement-fingerprint-version+))
      (rove:ok (= 2044300642419585876 (statement-shape-id shape)))))

(rove:deftest aggregate-subquery-fingerprint-can-be-unsupported
    (dolist (sql '("SELECT sum((SELECT v)) FROM (VALUES (1),(2)) s(v)"
                   "SELECT percentile_disc((SELECT 0.5)) WITHIN GROUP (ORDER BY v) FROM (VALUES (1),(2)) s(v)"
                   "SELECT percentile_disc(0.5) WITHIN GROUP (ORDER BY (SELECT v)) FROM (VALUES (1),(2)) s(v)"))
      (rove:ok (null (statement-select-fingerprint (prepare-select (first (parse-statements sql))))))))

(rove:deftest test-statement-select-fingerprint
    (flet ((fingerprint (sql)
             (statement-select-fingerprint (prepare-select (first (parse-statements sql))))))
      (let ((plain (fingerprint "select 1"))
            (cast (fingerprint "select 3::bigint")))
        (rove:ok (integerp plain))
        (rove:ok (eql plain (fingerprint "select 2")))
        (rove:ok (integerp cast))
        (rove:ok (eql cast (fingerprint "select 4::bigint")))
        (rove:ok (not (eql plain cast)))
        (rove:ok (not (eql plain (fingerprint "select 1 limit 1")))))
      (let ((union-all (fingerprint "select 1 union all select 2 order by 1 desc limit 3")))
        (rove:ok (integerp union-all))
        (rove:ok (eql union-all (fingerprint "select 4 union all select 5 order by 1 desc limit 6")))
        (rove:ok (not (eql union-all (fingerprint "select 4 union select 5 order by 1 desc limit 6"))))
        (rove:ok (not (eql union-all (fingerprint "select 4 union all select 5::bigint order by 1 desc limit 6"))))
        (rove:ok (not (eql union-all (fingerprint "select 4 union all select 5 order by 1 asc limit 6")))))
      (let ((derived (fingerprint "select x from (select 1 as x) s")))
        (rove:ok (integerp derived))
        (rove:ok (eql derived (fingerprint "select y from (select 2 as y) t")))
        (rove:ok (not (eql derived (fingerprint "select x from (select 1 + 2 as x) s")))))
      (let ((join (fingerprint "select a.x from (select 1 as x) a join (select 2 as x) b on a.x = b.x")))
        (rove:ok (integerp join))
        (rove:ok (eql join (fingerprint "select p.y from (select 3 as y) p join (select 4 as y) q on p.y = q.y")))
        (rove:ok (not (eql join (fingerprint "select a.x from (select 1 as x) a left join (select 2 as x) b on a.x = b.x"))))
        (rove:ok (not (eql join (fingerprint "select a.x from (select 1 as x) a join (select 2 as x) b on a.x < b.x")))))
      (let ((lower (fingerprint "select lower('abc')")))
        (rove:ok (integerp lower))
        (rove:ok (eql lower (fingerprint "select pg_catalog.lower('def')")))
        (let ((length (fingerprint "select length('abc'::text)"))
              (character-length (fingerprint "select character_length('abc'::text)")))
          (rove:ok (every #'integerp (list length character-length)))
          (rove:ok (not (eql length character-length)))))
      (let ((equality (fingerprint "select 1 where 2 = 3"))
            (ordering (fingerprint "select 1 where 2 > 3")))
        (rove:ok (integerp equality))
        (rove:ok (eql equality (fingerprint "select 4 where 5 = 6")))
        (rove:ok (integerp ordering))
        (rove:ok (not (eql equality ordering))))
      (let ((is-null (fingerprint "select 1 is null"))
            (is-not-null (fingerprint "select 1 is not null"))
            (true (fingerprint "select true")))
        (rove:ok (every #'integerp (list is-null is-not-null true)))
        (rove:ok (not (eql is-null is-not-null)))
        (rove:ok (eql true (fingerprint "select false"))))
      (let ((ordered (fingerprint "select 1 as x order by x desc")))
        (rove:ok (integerp ordered))
        (rove:ok (eql ordered (fingerprint "select 2 order by 1 desc")))
        (rove:ok (not (eql ordered (fingerprint "select 2 order by 1 asc")))))
      (let ((aggregates (fingerprint "select count(*), sum(1), sum(1)")))
        (rove:ok (integerp aggregates))
        (rove:ok (eql aggregates (fingerprint "select count(*), sum(2), sum(3)")))
        (rove:ok (not (eql aggregates (fingerprint "select count(1), sum(2), sum(3)")))))
      (let ((having (fingerprint "select count(*) having count(*) > 1 and 2 > 1")))
        (rove:ok (integerp having))
        (rove:ok (eql having (fingerprint "select count(*) having count(*) > 3 and 4 > 3")))
        (rove:ok (not (eql having
                           (fingerprint "select count(*) where 2 > 1 having count(*) > 1")))))))

(rove:deftest aggregate-filter-statement-fingerprint
    (flet ((fingerprint (sql)
             (statement-select-fingerprint (prepare-select (first (parse-statements sql))))))
      (dolist (over '("" " OVER ()"))
        (let ((plain (fingerprint (concatenate 'string "SELECT count(*)" over)))
              (equality (fingerprint (concatenate 'string "SELECT count(*) FILTER (WHERE 1 = 2)" over)))
              (other-values (fingerprint (concatenate 'string "SELECT count(*) FILTER (WHERE 3 = 4)" over)))
              (inequality (fingerprint (concatenate 'string "SELECT count(*) FILTER (WHERE 1 <> 2)" over))))
          (rove:ok (every #'integerp (list plain equality other-values inequality)))
          (rove:ok (eql equality other-values))
          (rove:ok (not (eql plain equality)))
          (rove:ok (not (eql equality inequality)))))))

(rove:deftest test-statement-fingerprint-rejects-unknown-node
    (let ((unknown '(:unknown-analyzed-node :type :int4 :typmod -1)))
      (rove:ok (null (statement-select-fingerprint (list :targets (list (list :expr unknown))))))
      (rove:ok (null (statement-dml-fingerprint
                      :insert (list :table (make-pg-class :oid 30000)
                                    :attnums '(1)
                                    :rows (list (list (list :assignment unknown :type :int4 :typmod -1)))))))))

(rove:deftest test-statement-dml-fingerprint
    (let ((table (make-pg-class :oid 30000))
          (column (make-pg-column :attnum 1)))
      (flet ((fingerprint (kind value &optional returning)
               (let* ((expression (list :const value :type :int4 :typmod -1))
                      (assignment (list :assignment expression :type :int4 :typmod -1)))
                 (statement-dml-fingerprint
                  kind (list :table table
                             :attnums (when (eq kind :insert) '(1))
                             :rows (when (eq kind :insert) (list (list assignment)))
                             :sets (when (eq kind :update) (list (cons column assignment)))
                             :returning (when returning (list (list :expr expression))))))))
        (let ((insert (fingerprint :insert 1))
              (update (fingerprint :update 1))
              (delete (fingerprint :delete 1)))
          (rove:ok (every #'integerp (list insert update delete)))
          (rove:ok (eql insert (fingerprint :insert 2)))
          (rove:ok (eql update (fingerprint :update 2)))
          (rove:ok (not (eql insert update)))
          (rove:ok (not (eql update delete)))
          (rove:ok (not (eql insert (fingerprint :insert 1 t))))))
      (rove:ok (null (statement-dml-fingerprint :merge (list :table table))))))

(rove:deftest test-statement-observation-lifecycle
    (let* ((*backend* (make-backend))
           (store (make-statement-statistics-store 4 64))
           (observation (make-statement-observation :store store :key '(1 2 t 10) :text "select"))
           (ticks 0)
           (*statement-observation-clock* (lambda () ticks)))
      (with-statement-planning ((analyzed (progn (incf ticks 3) :analyzed))
                                (query-id (progn (incf ticks 100) 10))
                                ((first second) (progn (incf ticks 5) (values analyzed :planned)))
                                planning-ticks t)
        (rove:ok (equal (list first second query-id) '(:analyzed :planned 10)))
        (rove:ok (= planning-ticks 8))
        (store-statement-statistics-phase
         store '(1 2 t 10) :planning (statement-observation-milliseconds planning-ticks) 0 "select"))
      (call-with-statement-execution-slice
       observation
       (lambda ()
         (rove:ok (eq *active-statement-observation* observation))
         (incf (statement-resource-usage-relation-reads *statement-resource-usage*) 2)
         (incf ticks 5)
         (incf (statement-observation-rows observation))))
      (rove:ok (null *active-statement-observation*))
      (rove:ok (null *statement-resource-usage*))
      (rove:ok (zerop (statement-phase-statistics-count
                       (statement-statistics-entry-execution
                        (first (snapshot-statement-statistics store))))))
      (reset-statement-statistics store)
      (incf ticks 1000)
      (call-with-statement-execution-slice
       observation
       (lambda ()
         (incf (statement-resource-usage-relation-reads *statement-resource-usage*))
         (incf ticks 7)
         (incf (statement-observation-rows observation))))
      (rove:ok (= 3 (statement-resource-usage-relation-reads
                     (statement-observation-resources observation))))
      (finish-statement-observation observation :success)
      (finish-statement-observation observation :success)
      (let* ((entry (first (snapshot-statement-statistics store)))
             (execution (statement-statistics-entry-execution entry)))
        (rove:ok (= 2 (statement-statistics-entry-rows entry)))
        (rove:ok (= 3 (statement-resource-usage-relation-reads
                       (statement-statistics-entry-resources entry))))
        (rove:ok (= 1 (statement-phase-statistics-count execution)))
        (rove:ok (= (statement-observation-milliseconds 12)
                    (statement-phase-statistics-total execution)))
        (rove:ok (zerop (statement-phase-statistics-count
                         (statement-statistics-entry-planning entry)))))
      (let ((failed (make-statement-observation :store store :key '(1 2 t 11))))
        (catch 'interrupted
          (call-with-statement-execution-slice
           failed (lambda () (incf ticks 20) (throw 'interrupted nil))))
        (rove:ok (eq :failed (statement-observation-terminal-status failed)))
        (finish-statement-observation failed :success)
        (rove:ok (= 1 (length (snapshot-statement-statistics store)))))))

(rove:deftest index-range-integer-parameter-widths
    (dolist (entry '((:int2 :int2) (:int4 :int2 :int4) (:int8 :int2 :int4 :int8)))
      (destructuring-bind (key-type &rest accepted) entry
        (dolist (input-type '(:int2 :int4 :int8 :numeric))
          (let ((comparison (list 1 ">=" nil input-type nil (list :parameter 1 :type input-type))))
            (rove:ok (eq (not (null (member input-type accepted)))
                         (not (null (index-comparison-usable-p comparison key-type))))))))))

(rove:deftest test-ordered-limit-restores-sort-after-index-replacement
    (let* ((table (make-pg-class :oid 91011 :name "stale_ordered_table"))
           (column '(:col 1 :type :int4 :typmod -1))
           (order (list (cons column t)))
           (scan (list :index-scan 0 91011 91013 nil nil nil :backward))
           (target (list :expr column :name "k" :type :int4 :typmod -1))
           (plan (%make-query-plan :physical (list :limit 2 (list :project (list target) scan)
                                                   order)))
           (relations (list (list :table table :path (make-select-scan-path)
                                  :row-source (lambda () (list #(1) #(8) #(2) #(5))))))
           (rows nil))
      (reconcile-query-plan-access-paths plan relations)
      (rove:ok (eq :top-n (first (query-plan-physical plan))))
      (rove:ok (eq :seq-scan (first scan)))
      (map-query-plan-rows plan relations (lambda (row) (push (aref (car row) 0) rows)))
      (rove:ok (equal '(8 5) (nreverse rows))
               "stale index admission still sorts the fallback before applying LIMIT")))

(rove:deftest unbounded-index-replacement-restores-projected-order
    (let* ((table (make-pg-class :oid 91011 :name "stale_unbounded_table"))
           (column '(:col 2 :type :int4 :typmod -1))
           (target (list :expr column :name "k" :type :int4 :typmod -1))
           (order '(((:sort-output 1 :type :int4) . t)))
           (scan (list :index-scan 0 91011 91013 nil nil nil :backward))
           (input (list :project (list target) (list :filter '(:bool t) scan)))
           (plan (%make-query-plan :physical input))
           (relations (list (list :table table :path (make-select-scan-path)
                                  :fallback-order order
                                  :row-source (lambda () (list #(1 3) #(2 9) #(3 6))))))
           (rows nil))
      (reconcile-query-plan-access-paths plan relations)
      (rove:ok (eq :seq-scan (first scan)))
      (rove:ok (eq :sort (first (query-plan-physical plan))))
      (map-query-plan-rows plan relations (lambda (row) (push (aref (car row) 0) rows)))
      (rove:ok (equal '(9 6 3) (nreverse rows)))))

(rove:deftest index-probe-negation-checks-operand-width
    (dolist (entry '((:int2 -32768) (:int4 -2147483648) (:int8 -9223372036854775808)))
      (destructuring-bind (type minimum) entry
        (flet ((negate (n)
                 (simple-equality-constant
                  (list :unary "-" (list :const n :type type :typmod -1) :type type :typmod -1))))
          (rove:ok (not (nth-value 1 (negate minimum))) "overflow cannot supply an index probe")
          (rove:ok (= (negate (1+ minimum)) (1- (- minimum))))))))

(cl-spec:defproperty index-residual-preserves-conjuncts
    ((shape (range integer 0 65535)) (value (range integer -32768 32767)))
  (:about index-scan-residual-filter)
  (:trials (:normal 64))
  (let* ((table (make-pg-class :oid 91011 :name "single_key"
                               :columns (vector (make-pg-column :type :int2))))
         (index (make-pg-index :oid 91013 :table-oid 91011 :columns '(1)))
         (parameter '(:parameter 1 :type :int4 :typmod -1))
         (*query-parameter-values* (vector value))
         (key (list :binop "=" parameter '(:col 1 :type :int2) :type :bool))
         (path (make-select-scan-path :kind :index-scan :index index :qual key :parameter-expr parameter))
         (relation (list :table table :path path))
         (scan (select-scan-plan-form 0 relation path t))
         (tree key))
    (dotimes (i 8)
      (let ((other (if (logbitp (+ 8 i) shape)
                       (list :or key (list :const nil :type :bool) :type :bool)
                       (copy-tree key))))
        (setf tree (if (logbitp i shape)
                       (list :and tree other :type :bool)
                       (list :and other tree :type :bool)))))
    (let* ((original (where-conjuncts tree))
           (expected (remove key original :test #'eq))
           (actual (where-conjuncts (index-scan-residual-filter tree scan (list relation)))))
      (and (= (length expected) (length actual))
           (every #'eq expected actual)
           (not (null (member key (where-conjuncts tree) :test #'eq)))))))

(rove:deftest exact-index-probe-retains-residual-filters
    (unit-check-property 'index-residual-preserves-conjuncts :expected-trials 64)
  (let* ((table (make-pg-class :oid 91011 :name "single_key"
                               :columns (vector (make-pg-column :type :int2))))
         (index (make-pg-index :oid 91013 :table-oid 91011 :columns '(1)))
         (column '(:col 1 :type :int2 :typmod -1))
         (parameter '(:parameter 1 :type :int8 :typmod -1))
         (*query-parameter-values* (vector 7))
         (qual (list :binop "=" parameter column :type :bool :typmod -1))
         (path (make-select-scan-path :kind :index-scan :index index
                                      :qual qual :parameter-expr parameter))
         (relation (list :table table :path path))
         (relations (list relation))
         (scan (select-scan-plan-form 0 relation path t)))
    (rove:ok (eq path (exact-index-equality-path qual scan relations)))
    (rove:testing "A cached terminal projection rechecks each portal's parameter and output mode"
                  (let* ((targets (list (list :expr column :type :int2)))
                         (filter (list :filter qual scan))
                         (root (list :project targets filter))
                         (plan (%make-query-plan :physical root))
                         (*iterator-index-scan-domain-p* t)
                         (*datum-origin-capture* nil)
                         (open (bind-terminal-index-rescan plan relations)))
                    (flet ((accepted-p (value)
                             (let* ((*query-parameter-values* (vector value))
                                    (iterator (funcall open relations 0)))
                               (unwind-protect (not (null iterator))
                                 (close-sql-iterator iterator)))))
                      (rove:ok (accepted-p 7))
                      (let ((replacement (copy-list relation)))
                        (setf (getf replacement :path) (copy-select-scan-path path))
                        (rove:ok (null (funcall open (list replacement) 0))))
                      (rove:ok (null (funcall open relations 1)))
                      (let ((*iterator-index-scan-domain-p* nil)) (rove:ok (not (accepted-p 7))))
                      (rove:ok (not (accepted-p 65543)))
                      (rove:ok (not (accepted-p +null+)))
                      (let ((*query-plan-instrumentation-p* t)) (rove:ok (not (accepted-p 7))))
                      (let ((*datum-origin-capture* t)) (rove:ok (not (accepted-p 7))))
                      (rove:ok (accepted-p -32768)))
                    (rove:testing "Repeated columns retain the Project row shape and require a fresh key check"
                                  (setf (second root) (list (first targets) (first targets)))
                                  (let* ((open-many (bind-terminal-index-rescan plan relations))
                                         (iterator (funcall open-many relations nil)))
                                    (unwind-protect (rove:ok iterator)
                                      (close-sql-iterator iterator))
                                    (rove:ok (null (funcall open-many relations 0)))
                                    (let ((*query-parameter-values* (vector 65543)))
                                      (rove:ok (null (funcall open-many relations nil))))
                                    (let ((*query-sort-project* (list root)))
                                      (rove:ok (null (funcall open-many relations nil)))))
                                  (let* ((place (bind-slot-projection (second root) :retain-input-p t))
                                         (row (vector 42))
                                         (projected (funcall place row nil)))
                                    (rove:ok (equalp (car projected) #(42 42)))
                                    (rove:ok (eq (cdr projected) row)))
                                  (setf (second root) (list (first targets) (list :expr '(:const 8 :type :int2))))
                                  (rove:ok (null (bind-terminal-index-rescan plan relations)))
                                  (setf (second root) targets))
                    (setf (second filter) (list :and qual '(:const nil :type :bool)))
                    (rove:ok (null (bind-terminal-index-rescan plan relations)))))
    (dolist (value '(-32768 1 32767))
      (let ((*query-parameter-values* (vector value)))
        (rove:ok (equalp (encode-index-key (list value) '(:int2))
                         (select-scan-index-key table path nil)))))
    (dolist (value (list -32769 32768 65537 +null+))
      (let ((*query-parameter-values* (vector value)))
        (rove:ok (null (select-scan-index-key table path nil))
                 "NULL and unrepresentable keys must not open a cursor")))
    (rove:ok (not (exact-index-equality-path (list :and qual '(:const nil :type :bool))
                                             scan relations)))
    (let* ((left (list :const +null+ :type :bool))
           (right '(:const nil :type :bool))
           (inner (list :and left qual :type :bool :typmod -1))
           (nested (list :and inner right :type :bool :typmod -1))
           (disjunction (list :or qual right :type :bool))
           (lookalike (copy-tree nested)))
      (rove:ok (null (index-scan-residual-filter qual scan relations)))
      (rove:ok (eq right (index-scan-residual-filter (list :and qual right) scan relations)))
      (rove:ok (equal (list :and left right :type :bool :typmod -1)
                      (index-scan-residual-filter nested scan relations)))
      (rove:ok (equal nested lookalike) "the original filter survives for another portal")
      (rove:ok (eq lookalike (index-scan-residual-filter lookalike scan relations)))
      (rove:ok (eq disjunction (index-scan-residual-filter disjunction scan relations)))
      (let ((*query-parameter-values* (vector 65543)))
        (rove:ok (eq nested (index-scan-residual-filter nested scan relations))
                 "a wrapped parameter still needs the heap comparison")))
    (setf (seventh scan) '(:parameter 2 :type :int2 :typmod -1))
    (rove:ok (not (exact-index-equality-path qual scan relations)))
    (setf (seventh scan) parameter
          (getf relation :path) (make-select-scan-path))
    (rove:ok (not (exact-index-equality-path qual scan relations)))
    ;; Both values encode to the same two bytes. Only one equals the heap key.
    (dolist (value '(7 65543))
      (let* ((term (list :binop "=" column (list :const value :type :int4 :typmod -1)
                         :type :bool :typmod -1))
             (probe (make-select-scan-path :kind :index-scan :index index :qual term
                                           :key (encode-index-key (list value) '(:int2)))))
        (setf (getf relation :path) probe)
        (rove:ok (eq (= value 7)
                     (not (null (exact-index-equality-path
                                 term (select-scan-plan-form 0 relation probe t) relations)))))))))

(rove:deftest integer-index-filter-survives-sequential-fallback
    (let* ((table (make-pg-class :oid 91011 :name "stale_integer_range"))
           (index (make-pg-index :oid 91013 :table-oid 91011))
           (column '(:col 1 :type :int4 :typmod -1))
           (qual (list :binop ">" column '(:const 2 :type :int4 :typmod -1)
                       :type :bool :typmod -1))
           (range (build-select-index-range nil '((1 ">" 2)) '(:int4)))
           (relation (list :table table
                           :path (make-select-scan-path :kind :index-scan :index index
                                                        :qual qual :range range)
                           :row-source (lambda () (list #(1) #(8) #(2) #(5)))))
           (scan (select-scan-plan-form 0 relation (getf relation :path) t))
           (filter (list :filter qual scan))
           (target (list :expr column :name "k" :type :int4 :typmod -1))
           (plan (%make-query-plan :physical (list :project (list target) filter)))
           (relations (list relation))
           (rows nil))
      (rove:ok (index-range-enforces-integer-filter-p qual scan relations))
      (setf (pg-index-expression-keys index) (list column))
      (rove:ok (not (index-range-enforces-integer-filter-p qual scan relations))
               "expression indexes retain heap rechecks")
      (setf (pg-index-expression-keys index) nil
            (getf relation :path) (make-select-scan-path))
      (reconcile-query-plan-access-paths plan relations)
      (rove:ok (eq :seq-scan (first scan)))
      (map-query-plan-rows plan relations (lambda (row) (push (aref (car row) 0) rows)))
      (rove:ok (equal '(8 5) (nreverse rows))
               "sequential fallback still applies the integer predicate")))

(rove:deftest test-ordered-aggregate-restores-sort-after-index-replacement
    (let* ((table (make-pg-class :oid 91011 :name "stale_aggregate_table"))
           (key '(:col 1 :type :int4 :typmod -1))
           (input (list :array '((:col 2 :type :text :typmod -1)
                                 (:const "," :type :text :typmod -1))
                        :type (sql-array-type :text) :typmod -1))
           (sort (list :keys '((2 :int4 t)) :order-inputs (list key)))
           (descriptor (list :kind :string-agg :type :text :input input :aggregate-sort sort))
           (scan (list :index-scan 0 91011 91013 nil nil nil :backward))
           (plan (%make-query-plan :physical (list :sorted-aggregate nil (list descriptor) scan)))
           (relations (list (list :table table :path (make-select-scan-path)
                                  :row-source (lambda () (list #(1 "a") #(8 "h") #(2 "b") #(5 "e"))))))
           (rows nil))
      (reconcile-query-plan-access-paths plan relations)
      (rove:ok (eq :seq-scan (first scan)))
      (map-query-plan-rows plan relations (lambda (row) (push (aref row 0) rows)))
      (rove:ok (equal '("h,e,b,a") rows)
               "The aggregate sorts rows from the replacement sequential scan.")))

(rove:deftest test-with-ties-cutoff-owns-boundary-keys
    (let* ((values (list 1 1 2 2 2 3 4))
           (keys (vector +null+ 0))
           (calls 0)
           (closed-p nil)
           (iterator
             (make-with-ties-limit-iterator
              2 1
              (lambda ()
                (make-sql-iterator
                 (lambda ()
                   (incf calls)
                   (when values
                     (let ((value (pop values)))
                       (setf (aref keys 1) value)
                       (values value t))))
                 (lambda () (setf closed-p t))))
              (lambda () keys))))
      (unwind-protect
           (progn
             (dolist (expected '(1 2 2 2))
               (rove:ok (equal (list expected t nil nil nil)
                               (multiple-value-list (sql-iterator-next iterator)))))
             (rove:ok (not (nth-value 1 (sql-iterator-next iterator))))
             (rove:ok (not (nth-value 1 (sql-iterator-next iterator))))
             (rove:ok (= calls 6) "Repeated pulls stop at the first nonpeer."))
        (close-sql-iterator iterator))
      (rove:ok closed-p))
  (let ((iterator (make-with-ties-limit-iterator
                   0 nil (lambda () (error "zero count opened input")) (constantly nil))))
    (unwind-protect
         (rove:ok (not (nth-value 1 (sql-iterator-next iterator))))
      (close-sql-iterator iterator))))

(rove:deftest test-text-concat-keeps-ascii-compact
    (let* ((left '(:parameter 1 :type :text :typmod -1))
           (right (list :const (make-string 1 :element-type 'character :initial-element #\z)
                        :type :text :typmod -1))
           (expression (analyze-text-concatenation left right))
           (*query-parameter-values* (vector (coerce "abc" 'base-string))))
      (let ((result (eval-expr expression nil)))
        (rove:ok (typep result 'base-string))
        (rove:ok (string= result "abcz")))
      (setf (aref *query-parameter-values* 0) "é猫")
      (rove:ok (string= (eval-expr expression nil) "é猫z"))
      (setf (aref *query-parameter-values* 0) +null+)
      (rove:ok (eq (eval-expr expression nil) +null+))))

(rove:deftest test-with-ties-uses-hidden-sort-keys
    (let* ((plan (plan-select-query
                  (first (parse-statements
                          "SELECT n FROM (VALUES (3, 2), (1, 1), (2, 1), (4, 3)) AS r(n, k)
                         ORDER BY k FETCH FIRST ROW WITH TIES"))))
           (limit (query-plan-physical plan))
           (rows nil))
      (rove:ok (eq :limit (first limit)))
      (rove:ok (eq :sort (first (third limit))))
      (map-query-plan-rows plan (getf (query-plan-prepared plan) :relations)
                           (lambda (row) (push (aref (car row) 0) rows)))
      (rove:ok (equal '(1 2) (nreverse rows)))))

(rove:deftest test-ordered-aggregate-proves-null-placement-after-filter
    (let* ((tenant '(:col 1 :type :int4 :typmod -1))
           (key '(:col 2 :type :int4 :typmod -1))
           (payload '(:col 3 :type :text :typmod -1))
           (table (make-pg-class :oid 91011 :name "nullable_aggregate_table"
                                 :columns (vector (make-pg-column :type :int4 :notnull t)
                                                  (make-pg-column :type :int4)
                                                  (make-pg-column :type :text))))
           (index (make-pg-index :oid 91013 :columns '(1 2)))
           (range (make-select-index-range :equality-count 1 :ordered-p t :backward-p t))
           (path (make-select-scan-path :index index :range range))
           (scan (list :index-scan 0 91011 91013 nil nil nil :backward))
           (filter (list :filter (list :binop ">=" key '(:const 0 :type :int4 :typmod -1)) scan))
           (relations (list (list :table table :path path))))
      (dolist (direction '(t :desc-nulls-last))
        (let* ((sort (list :keys (list '(1 :int4 nil) (list 2 :int4 direction))
                           :order-inputs (list tenant key)))
               (descriptor (list :kind :array-agg :input payload :aggregate-sort sort))
               (descriptors (list descriptor)))
          (rove:ok (eql (eq direction t)
                        (eq descriptors (aggregate-descriptors-for-admitted-input
                                         descriptors nil scan relations)))
                   "A nullable descending key needs its requested NULL placement.")
          (rove:ok (null (getf (first (aggregate-descriptors-for-admitted-input
                                       descriptors nil filter relations)) :aggregate-sort))
                   "The residual predicate excludes NULLs before the transition.")
          (rove:ok (eq sort (getf descriptor :aggregate-sort))
                   "Admission preserves the reusable sort descriptor.")
          (let* ((short-sort (list :keys '((1 :int4 nil)) :order-inputs (list tenant)))
                 (short (list :kind :array-agg :input payload :aggregate-sort short-sort))
                 (shared (list short descriptor))
                 (admitted (aggregate-descriptors-for-admitted-input shared nil filter relations)))
            (rove:ok (and (= (length admitted) 2)
                          (every (lambda (entry) (null (getf entry :aggregate-sort))) admitted))
                     "A proven longer index order also supplies the shorter prefix.")
            (rove:ok (eq short-sort (getf short :aggregate-sort)))
            (setf (getf short-sort :keys) '((1 :int4 t)))
            (rove:ok (eq shared (aggregate-descriptors-for-admitted-input shared nil filter relations))
                     "Conflicting orders retain their input descriptors."))))))

(rove:deftest test-explain-timing-off
    (let* ((ast (first (parse-statements "explain (analyze, timing off) select 1")))
           (plan (plan-select-query (getf ast :statement)))
           (*query-plan-instrumentation-p* :rows))
      (rove:ok (getf ast :analyze-p))
      (rove:ok (null (getf ast :timing-p)))
      (map-query-plan-rows plan nil (lambda (row) (declare (ignore row))))
      (let ((description (format-query-plan plan nil t)))
        (rove:ok (search "actual rows=" description))
        (rove:ok (search "loops=1" description))
        (rove:ok (not (search "actual time=" description))))
      (maphash (lambda (node metadata)
                 (declare (ignore node))
                 (rove:ok (zerop (plan-node-metadata-actual-total-time-ticks metadata))))
               (query-plan-metadata plan)))
  (let ((condition (handler-case
                       (progn (parse-statements "explain (timing on) select 1") nil)
                     (pg-error (error) error))))
    (rove:ok (and condition (string= (pg-error-sqlstate condition) "22023")))))

(rove:deftest test-explain-empty-rescan-average
    (let* ((plan (plan-select-query (first (parse-statements "select 1"))))
           (*active-query-plan* plan)
           (*query-plan-instrumentation-p* t)
           (clock 0)
           (*statement-observation-clock* (lambda () clock))
           (node (query-plan-physical plan))
           (metadata (gethash node (query-plan-metadata plan))))
      (dolist (present-p '(t nil))
        (let ((iterator (instrument-physical-plan-iterator
                         node (make-sql-iterator
                               (lambda ()
                                 (incf clock (if present-p 3 7))
                                 (values #(1) present-p))))))
          (unwind-protect (sql-iterator-next iterator)
            (close-sql-iterator iterator))))
      (rove:ok (= 2 (plan-node-metadata-actual-loops metadata)))
      (rove:ok (= 1/2 (plan-node-metadata-actual-rows metadata)))
      (rove:ok (= 10 (plan-node-metadata-actual-total-time-ticks metadata)))))

(rove:deftest test-explain-resets-hash-work-across-cte-references
    (let* ((node (list :hash-join nil '(:result) '(:result)))
           (child (%make-query-plan :physical node))
           (plan (%make-query-plan :physical '(:result)
                                   :prepared (list :relations (list (list :cte-reference-plan child)))))
           (metadata (make-plan-node-metadata :estimated-rows 42 :actual-loops 2
                                              :hash-join-stats (make-hash-join-stats :build-blocks 17))))
      (setf (gethash node (query-plan-metadata child)) metadata)
      (reset-query-plan-tree-instrumentation plan)
      (rove:ok (zerop (plan-node-metadata-actual-loops metadata)))
      (rove:ok (null (plan-node-metadata-hash-join-stats metadata)))
      (rove:ok (= 42 (plan-node-metadata-estimated-rows metadata)))))

(rove:deftest test-fused-observer-keeps-one-plan-owner
    (let* ((node (list :result))
           (owner (%make-query-plan :physical node))
           (other (%make-query-plan :physical node))
           (mine (make-plan-node-metadata))
           (theirs (make-plan-node-metadata))
           (*active-query-plan* owner)
           (*query-plan-instrumentation-p* t)
           (*statement-resource-usage* (make-statement-resource-usage))
           (ticks 0)
           (*statement-observation-clock* (lambda () ticks)))
      (setf (gethash node (query-plan-metadata owner)) mine
            (gethash node (query-plan-metadata other)) theirs)
      (let ((observe (make-plan-node-cardinality-observer (active-node-metadata node)))
            (*active-query-plan* other))
        (flet ((scan ()
                 (charge-statement-resource statement-resource-usage-relation-reads)
                 (incf ticks 7)
                 (values :answer 17)))
          (rove:ok (equal '(:answer 17) (multiple-value-list (funcall observe #'scan))))
          (let ((*query-plan-instrumentation-p* nil))
            (rove:ok (equal '(:answer 17) (multiple-value-list (funcall observe #'scan)))))
          (rove:ok (eq :failed (catch 'stop
                                 (funcall observe (lambda () (incf ticks 3) (throw 'stop :failed))))))))
      (rove:ok (= 17 (plan-node-metadata-actual-row-count mine)))
      (rove:ok (= 2 (plan-node-metadata-actual-loops mine)))
      (rove:ok (= 10 (plan-node-metadata-actual-startup-time-ticks mine)
                  (plan-node-metadata-actual-total-time-ticks mine)))
      (rove:ok (= 2 (statement-resource-usage-relation-reads *statement-resource-usage*)))
      (rove:ok (let ((usage (plan-node-metadata-resources mine)))
                 (and usage (= 1 (statement-resource-usage-relation-reads usage)))))
      (rove:ok (zerop (plan-node-metadata-actual-loops theirs)))
      (rove:ok (null (plan-node-metadata-resources theirs)))))

(rove:deftest blocking-observation-preserves-large-counts
    (let* ((node (list :bitmap-index-scan))
           (map (make-hash-table :test #'eq))
           (metadata (make-plan-node-metadata :actual-loops most-positive-fixnum
                                              :actual-row-count most-positive-fixnum))
           (*query-plan-instrumentation-p* :rows)
           (*statement-observation-clock* (lambda () (error "timed an untimed scan")))
           (observe (bitmap-input-observer map))
           (large (1+ most-positive-fixnum)))
      (setf (gethash node map) metadata)
      (funcall observe node (constantly 1))
      (rove:ok (= large (plan-node-metadata-actual-row-count metadata)))
      (funcall observe node (constantly large))
      (let ((*query-plan-instrumentation-p* nil)
            (visited nil))
        (funcall observe node (lambda () (setf visited t) 13))
        (rove:ok visited))
      (rove:ok (= (1+ large) (plan-node-metadata-actual-loops metadata)))
      (rove:ok (= (* 2 large) (plan-node-metadata-actual-row-count metadata)))))

(rove:deftest test-explain-inclusive-resource-deltas
    (let* ((plan (plan-select-query (first (parse-statements "select 1"))))
           (*active-query-plan* plan)
           (*query-plan-instrumentation-p* t)
           (ticks 0)
           (*statement-observation-clock* (lambda () ticks))
           (*statement-resource-usage* (make-statement-resource-usage))
           (parent (query-plan-physical plan))
           (child (first (physical-plan-node-children parent)))
           (leaf (make-sql-iterator
                  (lambda ()
                    (charge-statement-resource statement-resource-usage-relation-reads)
                    (charge-statement-resource statement-resource-usage-spill-read-bytes 3)
                    (incf ticks 4)
                    (values #(1) t))))
           (iterator (instrument-physical-plan-iterator
                      parent (instrument-physical-plan-iterator child leaf))))
      (unwind-protect
           (progn
             (dotimes (pull 2) (sql-iterator-next iterator))
             (rove:ok (= 2 (statement-resource-usage-relation-reads *statement-resource-usage*)))
             (dolist (node (list parent child))
               (let* ((metadata (gethash node (query-plan-metadata plan)))
                      (resources (plan-node-metadata-resources metadata)))
                 (rove:ok (= 4 (plan-node-metadata-actual-startup-time-ticks metadata)))
                 (rove:ok (= 8 (plan-node-metadata-actual-total-time-ticks metadata)))
                 (rove:ok (= 2 (statement-resource-usage-relation-reads resources)))
                 (rove:ok (= 6 (statement-resource-usage-spill-read-bytes resources))))))
        (close-sql-iterator iterator))))

(rove:deftest explain-pulls-isolate-nested-statement-resources
    (let ((outer (make-statement-resource-usage))
          (inner (make-statement-resource-usage))
          (parent (make-plan-node-metadata))
          (child (make-plan-node-metadata))
          (nested (make-plan-node-metadata))
          (evaluations 0))
      (with-plan-resource-target (parent outer)
        (with-plan-resource-target (child outer)
          (with-plan-resource-target (nested inner)
            (charge-statement-resource statement-resource-usage-relation-reads 13 inner)
            ;; A spill callback can retain its original accumulator.
            (charge-statement-resource statement-resource-usage-relation-reads (progn (incf evaluations) 5) outer)))
        (charge-statement-resource statement-resource-usage-relation-reads 2 outer))
      (charge-statement-resource statement-resource-usage-relation-reads 3 outer)
      (rove:ok (= 1 evaluations))
      (rove:ok (= 10 (statement-resource-usage-relation-reads outer)))
      (rove:ok (= 13 (statement-resource-usage-relation-reads inner)))
      (flet ((reads (node)
               (statement-resource-usage-relation-reads (plan-node-metadata-resources node))))
        (rove:ok (= 7 (reads parent)))
        (rove:ok (= 5 (reads child)))
        (rove:ok (= 13 (reads nested))))))

(rove:deftest test-explain-pull-modes-and-unwind
    (let* ((*active-query-plan* (plan-select-query (first (parse-statements "select 1"))))
           (node (query-plan-physical *active-query-plan*))
           (metadata (gethash node (query-plan-metadata *active-query-plan*)))
           (*query-plan-instrumentation-p* :rows)
           (*statement-resource-usage* nil)
           (ticks 0)
           (*statement-observation-clock* (lambda () ticks))
           (input (make-sql-iterator
                   (lambda ()
                     (incf ticks 3)
                     (let ((usage *statement-resource-usage*))
                       (when usage
                         (charge-statement-resource statement-resource-usage-clean-cache-hits 2 usage)
                         (charge-statement-resource statement-resource-usage-relation-writes 3 usage)
                         (charge-statement-resource statement-resource-usage-spill-written-bytes 5 usage)
                         (charge-statement-resource statement-resource-usage-wal-records 7 usage)
                         (charge-statement-resource statement-resource-usage-wal-bytes 11 usage)
                         (throw 'abort-pull :aborted)))
                     (values :row t :origins :toast :presence))))
           (iterator (instrument-physical-plan-iterator node input)))
      (unwind-protect
           (progn
             (rove:ok (equal '(:row t :origins :toast :presence)
                             (multiple-value-list (sql-iterator-next iterator))))
             (rove:ok (null (plan-node-metadata-resources metadata)))
             (let ((*query-plan-instrumentation-p* t)
                   (*statement-resource-usage* (make-statement-resource-usage)))
               (setf (statement-resource-usage-wal-bytes *statement-resource-usage*) most-positive-fixnum)
               (rove:ok (eq :aborted (catch 'abort-pull (sql-iterator-next iterator)))))
             (let ((totals (plan-node-metadata-resources metadata)))
               (rove:ok (= 2 (statement-resource-usage-clean-cache-hits totals)))
               (rove:ok (= 3 (statement-resource-usage-relation-writes totals)))
               (rove:ok (= 5 (statement-resource-usage-spill-written-bytes totals)))
               (rove:ok (= 7 (statement-resource-usage-wal-records totals)))
               (rove:ok (= 11 (statement-resource-usage-wal-bytes totals))))
             (rove:ok (= 1 (plan-node-metadata-actual-loops metadata)))
             (rove:ok (= 1 (plan-node-metadata-actual-row-count metadata)))
             (rove:ok (zerop (plan-node-metadata-actual-startup-time-ticks metadata)))
             (rove:ok (= 3 (plan-node-metadata-actual-total-time-ticks metadata))))
        (close-sql-iterator iterator))))

(rove:deftest test-explain-json
    (let* ((ast (first (parse-statements "explain (format 'JSON', analyze +1, timing -0) select 1")))
           (plan (plan-select-query (getf ast :statement)))
           (*query-plan-instrumentation-p* :rows))
      (rove:ok (eq (getf ast :format) :json))
      (rove:ok (not (getf ast :timing-p)))
      (map-query-plan-rows plan nil (lambda (row) (declare (ignore row))))
      (let ((description (format-query-plan-json plan nil t nil 0.25d0 0.125d0)))
        (rove:ok (equal (sql-json-input description) description))
        (rove:ok (search "\"Plans\":[" description))
        (rove:ok (search "\"Actual Rows\":1.00" description))
        (rove:ok (search "\"Actual Loops\":1" description))
        (rove:ok (search "\"Execution Time\":0.250" description))
        (rove:ok (search "\"Planning Time\":0.125" description))
        (rove:ok (search "\"Parent Relationship\":\"Outer\"" description))
        (rove:ok (not (search "\"Actual Total Time\"" description))))))

(rove:deftest test-explain-dependent-plans
    (let* ((*backend* (make-backend))
           (statement (first (parse-statements
                              "with q as materialized (select 2 as x) select (select x from q)")))
           (plan (plan-select-query statement)))
      (unwind-protect
           (call-with-admitted-select-plan
            plan
            (lambda (relations)
              (let ((text (format-query-plan plan relations))
                    (json (format-query-plan-json plan relations nil nil 0.0d0)))
                (rove:ok (equal (sql-json-input json) json))
                (dolist (label '("InitPlan 1 (scalar)" "CTE q (shared)"))
                  (rove:ok (search label text))
                  (rove:ok (search (format nil "\"Subplan Name\":~s" label) json))))))
        (reset-backend-transaction *backend*))))

(rove:deftest explain-json-escapes-dependent-plan-names
    (let* ((*backend* (make-backend))
           (statement (first (parse-statements
                              "with \"q\"\"é\" as materialized (select 2 as x) select (select x from \"q\"\"é\")")))
           (plan (plan-select-query statement)))
      (unwind-protect
           (call-with-admitted-select-plan
            plan
            (lambda (relations)
              (let ((json (format-query-plan-json plan relations nil nil 0.0d0)))
                (rove:ok (equal (sql-json-input json) json))
                (rove:ok (search "\"CTE Name\":\"q\\\"é\"" json))
                (rove:ok (search "\"Subplan Name\":\"CTE q\\\"é (shared)\"" json)))))
        (reset-backend-transaction *backend*))))

(rove:deftest test-explain-filtered-rows
    (let* ((*backend* (make-backend))
           (ast (first (parse-statements
                        "select x from (select 1 as x union all select 2
                                      union all select 3 union all select null::int) v where x > 2")))
           (plan (plan-select-query ast))
           (*query-plan-instrumentation-p* :rows))
      (unwind-protect
           (call-with-admitted-select-plan
            plan
            (lambda (relations)
              (dotimes (run 2)
                (map-query-plan-rows plan relations (lambda (row) (declare (ignore row))))
                (let ((text (format-query-plan plan relations t))
                      (json (format-query-plan-json plan relations t nil 0.0d0)))
                  (rove:ok (search "Rows Removed by Filter: 3" text))
                  (rove:ok (equal (sql-json-input json) json))
                  (rove:ok (search "\"Rows Removed by Filter\":3" json))))))
        (reset-backend-transaction *backend*))))

(rove:deftest test-explain-join-filtered-rows
    (let ((*backend* (make-backend))
          (*query-plan-instrumentation-p* :rows))
      (unwind-protect
           (loop for (sql rejected) in
                 '(("select a.x from (select 1 x union all select 2) a
                   left join (select 1 x union all select 3 union all select null::int) b
                   on a.x = b.x" 5)
                   ("select a.x from (select 1 x union all select 2) a
                   left join lateral (select a.x + 1 y) b on a.x = b.y" 2))
                 for plan = (plan-select-query (first (parse-statements sql)))
                 do (call-with-admitted-select-plan
                     plan
                     (lambda (relations)
                       (let ((count 0))
                         (map-query-plan-rows plan relations (lambda (row)
                                                               (declare (ignore row))
                                                               (incf count)))
                         (rove:ok (= count 2))
                         (rove:ok (search (format nil "Rows Removed by Join Filter: ~d" rejected)
                                          (format-query-plan plan relations t)))
                         (rove:ok (search (format nil "\"Rows Removed by Join Filter\":~d" rejected)
                                          (format-query-plan-json plan relations t nil 0.0d0)))))))
        (reset-backend-transaction *backend*))))

(rove:deftest ordinary-portal-builds-only-executable-plans
    (flet ((portal-plan ()
             (prepare-select-result (first (parse-statements "select count(*)")))))
      (let* ((plan (portal-plan))
             (full (plan-select-query (first (parse-statements "select count(*)"))))
             (rows nil))
        (rove:ok (equalp (query-plan-physical plan) (query-plan-physical full)))
        (rove:ok (query-plan-logical full))
        (rove:ok (query-plan-alternatives full))
        (rove:ok (null (query-plan-logical plan)))
        (rove:ok (null (query-plan-alternatives plan)))
        (rove:ok (zerop (hash-table-count (query-plan-metadata plan))))
        (map-query-plan-rows plan nil (lambda (row) (push (aref (car row) 0) rows)))
        (rove:ok (equal rows '(1))))
      (let* ((ast (first (parse-statements "select s.x from (select 7 as x) s")))
             (plan (prepare-select-result ast))
             (relations (getf (query-plan-prepared plan) :relations))
             (source (first relations))
             (rows nil))
        (rove:ok (null (query-plan-logical plan)))
        (rove:ng (getf source :subquery-logical))
        (rove:ng (query-plan-alternatives (getf source :subquery-plan)))
        (rove:ok (getf source :subquery-physical))
        (map-query-plan-rows plan relations (lambda (row) (push (aref (car row) 0) rows)))
        (rove:ok (equal rows '(7))))
      (dolist (mode '(:rows :estimates))
        (let* ((*query-plan-instrumentation-p* (and (eq mode :rows) :rows))
               (*explain-estimates-p* (eq mode :estimates))
               (plan (portal-plan))
               (root (query-plan-physical plan)))
          (rove:ok (query-plan-logical plan))
          (rove:ok (gethash root (query-plan-metadata plan)))
          (if *explain-estimates-p*
              (rove:ok (plan-node-metadata-estimated-rows (gethash root (query-plan-metadata plan))))
              (progn
                (map-query-plan-rows plan nil (lambda (row) (declare (ignore row))))
                (rove:ok (= 1 (plan-node-metadata-actual-rows (gethash root (query-plan-metadata plan)))))))))))

(rove:deftest portal-set-arms-keep-executable-relation-handles
    (dolist (mode '(:ordinary :rows :estimates))
      (let* ((*query-plan-instrumentation-p* (and (eq mode :rows) :rows))
             (*explain-estimates-p* (eq mode :estimates))
             (ast (first (parse-statements
                          "select a.x from (select 7 as x) a union all select b.x from (select 9 as x) b")))
             (plan (prepare-select-result ast))
             (relations (getf (query-plan-prepared plan) :relations))
             (nodes (collect-query-plan-nodes (query-plan-physical plan)))
             (handles (mapcar #'second (remove-if-not #'query-plan-relation-node-p nodes)))
             (rows nil))
        (rove:ok (equal handles '(0 1)))
        (rove:ok (= 2 (length relations)))
        (if (eq mode :ordinary)
            (progn
              (rove:ng (query-plan-logical plan))
              (rove:ok (zerop (hash-table-count (query-plan-metadata plan))))
              (dolist (relation relations)
                (rove:ng (getf relation :subquery-logical))
                (rove:ng (query-plan-alternatives (getf relation :subquery-plan)))))
            (progn
              (rove:ok (query-plan-logical plan))
              (rove:ok (every (lambda (node) (gethash node (query-plan-metadata plan))) nodes))
              (dolist (relation relations)
                (rove:ok (getf relation :subquery-logical))
                (rove:ok (query-plan-alternatives (getf relation :subquery-plan))))))
        (map-query-plan-rows plan relations (lambda (row) (push (aref (car row) 0) rows)))
        (rove:ok (equal (nreverse rows) '(7 9))))))

(rove:deftest test-query-plan-ir-and-count-aggregate
    (let* ((ast (first (parse-statements
                        "select category, count(*) as n from events group by category order by n desc limit 2")))
           (targets (getf ast :targets)))
      (rove:ok (string= (second (first (getf ast :group-by))) "category")
               "SELECT parser retains GROUP BY expressions")
      (rove:ok (equal (getf (second targets) :expr) '(:func "count" nil :call-star t))
               "SELECT parser preserves the COUNT(*) call and its decoration")
      (rove:ok (= (length (parse-statements "select *, count(*) from events")) 1)
               "SELECT parser accepts a star mixed with other targets")
      (rove:ok (getf (first (parse-statements
                             "select count(*) from events having count(*) > 1"))
                     :having)
               "SELECT parser retains the HAVING qualification")
      (let ((plain (first (parse-statements "explain select 1")))
            (analyze (first (parse-statements "explain analyze select 1")))
            (parenthesized
              (first (parse-statements "explain (analyze) select 1"))))
        (rove:ok (not (getf plain :analyze-p))
                 "EXPLAIN keeps ordinary plans non-executing")
        (rove:ok (getf analyze :analyze-p)
                 "EXPLAIN ANALYZE is retained in the statement IR")
        (rove:ok (getf parenthesized :analyze-p)
                 "EXPLAIN (ANALYZE) is accepted")))
  (let* ((plan (plan-select-query
                (first (parse-statements "select count(*)"))))
         (logical (query-plan-logical plan))
         (physical (query-plan-physical plan))
         (rows '())
         (aggregate-node
           (find :hash-aggregate (collect-query-plan-nodes physical)
                 :key #'first)))
    (rove:ok (eq (first (third logical)) :aggregate)
             "logical plan uses an abstract aggregate operator")
    (rove:ok (eq (first (third physical)) :hash-aggregate)
             "physical plan selects HashAggregate")
    (map-query-plan-rows plan nil (lambda (row) (declare (ignore row))))
    (rove:ok (zerop (plan-node-metadata-actual-loops
                     (gethash aggregate-node (query-plan-metadata plan))))
             "ordinary execution leaves EXPLAIN ANALYZE counters untouched")
    (let ((*query-plan-instrumentation-p* t))
      (map-query-plan-rows plan nil
                           (lambda (row) (push (aref (car row) 0) rows))))
    (rove:ok (equal (nreverse rows) '(1))
             "interpreter executes a plain COUNT(*) over its input")
    (rove:ok (= (plan-node-metadata-actual-rows
                 (gethash aggregate-node (query-plan-metadata plan)))
                1)
             "operator sidecar records actual aggregate output rows")
    (let ((metadata (gethash aggregate-node (query-plan-metadata plan))))
      (rove:ok (= (plan-node-metadata-actual-loops metadata) 1)
               "EXPLAIN ANALYZE records one aggregate loop")
      (rove:ok (and (>= (plan-node-metadata-actual-startup-time-ticks metadata) 0)
                    (>= (plan-node-metadata-actual-total-time-ticks metadata) 0))
               "EXPLAIN ANALYZE records nonnegative aggregate timings")
      (let ((formatted (format-query-plan plan nil t 1.25d0)))
        (rove:ok (and (search "(actual time=" formatted)
                      (search "Execution Time: 1.250 ms" formatted))
                 "EXPLAIN ANALYZE formats node and statement timings")))
    (let* ((source-node
             (first (physical-plan-node-children aggregate-node)))
           (root-metadata
             (gethash physical (query-plan-metadata plan)))
           (aggregate-metadata
             (gethash aggregate-node (query-plan-metadata plan)))
           (source-metadata
             (gethash source-node (query-plan-metadata plan))))
      (rove:ok (and source-node root-metadata source-metadata)
               "instrumented aggregate plan has at least three measured levels")
      (rove:ok (>= (plan-node-metadata-actual-total-time-ticks root-metadata)
                   (plan-node-metadata-actual-total-time-ticks aggregate-metadata))
               "EXPLAIN ANALYZE parent timing includes its child exactly once")
      (rove:ok (>= (plan-node-metadata-actual-total-time-ticks aggregate-metadata)
                   (plan-node-metadata-actual-total-time-ticks source-metadata))
               "EXPLAIN ANALYZE aggregate timing includes its input exactly once"))
    (let ((*query-plan-instrumentation-p* t))
      (map-query-plan-rows plan nil (lambda (row) (declare (ignore row)))))
    (rove:ok (= (plan-node-metadata-actual-loops
                 (gethash aggregate-node (query-plan-metadata plan)))
                1)
             "each instrumented execution resets actual loop counters"))
  (let* ((plan (plan-select-query
                (first (parse-statements "select 7, count(*) where 1 = 0"))))
         (rows '()))
    (map-query-plan-rows plan nil (lambda (row) (push (car row) rows)))
    (rove:ok (equalp (nreverse rows) (list #(7 0)))
             "global COUNT(*) emits one zero row for empty input and permits constants"))
  (let* ((plan (plan-select-query
                (first (parse-statements "select true, count(*) where 1 = 0"))))
         (rows '()))
    (map-query-plan-rows plan nil (lambda (row) (push (car row) rows)))
    (rove:ok (equalp (nreverse rows) (list #(t 0)))
             "global COUNT(*) permits row-independent boolean projections"))
  (let* ((group-ref (aggregate-output-ref 1 :int4))
         (targets (list (list :name "category" :expr group-ref)
                        (list :name "category" :expr (copy-tree group-ref))))
         (order (analyze-aggregate-order
                 (list (list :expr '(:column "category") :desc nil))
                 nil targets nil)))
    (rove:ok (equal (caar order) group-ref)
             "ORDER BY accepts duplicate output names for the same expression")))

(rove:deftest test-parameterized-join-streaming-and-reordered-slots
    (let ((rows '()))
      (let ((iterator
              (make-lateral-join-iterator
               (list :type :left :qual '(:bool t) :left-width 1 :right-width 1)
               (make-rove-row-iterator (list #(10) #(20)))
               (lambda (outer origins presence)
                 (declare (ignore origins presence))
                 (make-rove-row-iterator (when (= (aref outer 0) 10) (list #(100))))))))
        (unwind-protect (map-sql-iterator iterator (lambda (row) (push row rows)))
          (close-sql-iterator iterator)))
      (rove:ok (equalp (nreverse rows) (list #(10 100) (vector 20 +null+)))
               "parameterized LEFT join emits matches and null-extends misses"))
  (rove:ok (equalp
            (funcall (bind-select-join-pair '(:reordered t :right-offset 1 :qual (:bool t)))
                     (vector 10 +null+ 30) #(20) nil nil nil nil)
            #(10 20 30))
           "greedy join execution writes rows into source-order Var slots"))

(rove:deftest sql-regex-and-pg-are-coverage
    (let ((nl (format nil "a~%b")))
      (dolist (c `(("abc" "a.c" "" t) ("abc" "a.c" "i" t) ("ABC" "a.c" "c" nil)
                                      ("ABC" "a.c" "i" t) (,nl "a.b" "s" t) (,nl "a.b" "n" nil)
                                      (,nl "^b" "m" t) (,nl "^b" "p" nil) (,nl "a.b" "w" t)
                                      ("abc" "a b c" "x" t) ("abc" "a b c" "t" nil)
                                      ("a+b" "a+b" "q" t) ("aab" "a+b" "q" nil) ("abc" "a\\(b\\)c" "b" t)
                                      ("abc" "***=a+b" "" nil) ("a+b" "***=a+b" "" t) ("abc" "***:ab" "b" t)
                                      ("foobar" "^foo" "" t) ("foobar" "bar$" "" t)
                                      ("foobar" "\\Afoo" "" t) ("foobar" "bar\\Z" "" t)
                                      ("foo bar" "\\mfoo\\M" "" t) ("foobar" "\\mfoo\\M" "" nil)
                                      ("foo bar" "\\yfoo\\y" "" t) ("foobar" "\\Ybar" "" t)
                                      ("a1Z_ " "[a-z][0-9][A-Z]_\\s" "" t)
                                      ("a1" "\\d\\D" "" nil) ("1a" "\\d\\D" "" t)
                                      ("a1" "[[:alpha:]][[:digit:]]" "" t) ("Az" "[[:upper:]][[:lower:]]" "" t)
                                      ("a " "[[:alnum:]][[:space:]]" "" t) ("!" "[^a-zA-Z0-9]" "" t)
                                      ("cat" "dog|cat|bird" "" t) ("abbc" "(?:a)(b{2,3}?)c" "" t)
                                      ("abab" "(ab)\\1" "" t) ("abac" "(ab)\\1" "" nil)
                                      ("aaabbb" "(a+)\\1" "" t)
                                      ("foobar" "foo(?=bar)" "" t) ("foobaz" "foo(?=bar)" "" nil)
                                      ("foobaz" "foo(?!bar)" "" t) ("foobar" "foo(?!bar)" "" nil)
                                      ("foobar" "(?<=foo)bar" "" t) ("xxbar" "(?<=foo)bar" "" nil)
                                      ("xxbar" "(?<!foo)bar" "" t) ("foobar" "(?<!foo)bar" "" nil)
                                      ("abbbbb" "ab{2,5}" "" t) ("a" "ab{2,5}" "" nil)
                                      ("ab" "ab*?" "" t) ("abb" "ab+?" "" t)
                                      ("éà" "é." "" t) ("αβγ" "α.γ" "" t) ("日本語" "日本." "" t)
                                      ("αβ" "(α)\\1" "" nil) ("αα" "(α)\\1" "" t)))
        (destructuring-bind (text pat opts expected) c
          (rove:ok (eq expected (not (null (sql-regexp-like text pat opts))))
                   (format nil "~s ~s ~s" text pat opts)))))
  (dolist (c '(("~" "abc" "b" t) ("!~" "abc" "z" t) ("~*" "ABC" "b" t)
               ("!~*" "ABC" "z" t) ("~" "abc" "z" nil) ("!~" "abc" "b" nil)))
    (destructuring-bind (op left right expected) c
      (rove:ok (eq expected (sql-regex-operator op left right)))))
  (rove:ok (eq +null+ (sql-regex-operator "~" +null+ "a")))
  (rove:ok (eq +null+ (sql-regex-operator "~" "a" +null+)))
  (dolist (op '("~" "!~" "~*" "!~*"))
    (rove:ok (regex-operator-p op)))
  (rove:ng (regex-operator-p "~~"))
  (rove:ok (equal "123" (sql-regex-substring "abc123def" "([0-9]+)")))
  (rove:ok (equal "abc" (sql-regex-substring "abcdef" "a.c")))
  (rove:ok (eq +null+ (sql-regex-substring "abcdef" "[0-9]+")))
  (dolist (c '(("abc" "a%c" "\\" "abc") ("abc" "a_c" "\\" "abc")
               ("abbbc" "a(b|d)+c" "\\" "abbbc") ("abc" "a[b-d]c" "\\" "abc")
               ("a%c" "a\\%c" "\\" "a%c") ("abc" "a?b*c" "\\" "abc")
               ("abbc" "ab{2}c" "\\" "abbc") ("xyz" "a%c" "\\" :null)
               ("éx" "[é]_" "ü" "éx") ("éx" "[üé]_" "ü" "éx")
               ("éxy" "[é]%" "ü" "éxy") ("éxy" "[é]_" "ü" :null)
               ("β7" "[^α]_" "ğ" "β7") ("]ß" "[]Ä]_" "ž" "]ß")
               ("é7" "[é]_" "" "é7") ("ü7" "[üü]_" "ü" "ü7")))
    (destructuring-bind (text pat esc expected) c
      (rove:ok (equal (if (eq expected :null) +null+ expected)
                      (sql-similar-substring text pat esc))
               (format nil "~s ~s" text pat))))
  (rove:ok (signals-sqlstate-p "22023" (sql-regexp-like "a" "a" "z")))
  (rove:ok (signals-sqlstate-p "22023" (sql-regexp-like "a" "a" "g")))
  (rove:ok (signals-sqlstate-p "2201B" (sql-regexp-like "a" "a" "qm")))
  (rove:ok (signals-sqlstate-p "2201B" (sql-regex-match-p "a" "(unclosed"))))

(rove:deftest sql-datetime-and-interval-coverage
    (let ((utc (sql-load-timezone "UTC"))
          (d (sql-date-input "2024-02-29")))
      (rove:ok (equal "2024-02-29" (sql-date-output d :iso :mdy)))
      (rove:ok (equal "02/29/2024" (sql-date-output d :sql :mdy)))
      (rove:ok (equal "29.02.2024" (sql-date-output d :german :dmy)))
      (rove:ok (eql (sql-date-input "2024-03-01") (sql-date-arithmetic "+" d 1 :date :int4)))
      (rove:ok (eql (sql-date-input "2024-02-28") (sql-date-arithmetic "-" d 1 :date :int4)))
      (rove:ok (eql 1 (sql-date-arithmetic "-" (sql-date-input "2024-03-01") d :date :date)))
      (dolist (c '(("2024-01-15" :mdy "2024-01-15") ("01/15/2024" :mdy "2024-01-15")
                   ("15/01/2024" :dmy "2024-01-15") ("2024/01/15" :ymd "2024-01-15")
                   ("infinity" :mdy "infinity") ("-infinity" :mdy "-infinity")
                   ("2024-01-15 BC" :mdy "2024-01-15 BC")))
        (destructuring-bind (input order expected) c
          (rove:ok (equal expected (sql-date-output (sql-date-input input nil order))))))
      (rove:ok (signals-sqlstate-p "22008" (sql-date-input "2023-02-29")))
      (rove:ok (signals-sqlstate-p "22007" (sql-date-input "not-a-date")))
      (dolist (c '(("00:00:00" -1 "00:00:00") ("12:34:56" -1 "12:34:56")
                   ("23:59:59.123456" -1 "23:59:59.123456") ("24:00:00" -1 "24:00:00")
                   ("12:34:56.1234" 2 "12:34:56.12")))
        (destructuring-bind (input typmod expected) c
          (rove:ok (equal expected (sql-time-output (sql-time-input input typmod))))))
      (rove:ok (signals-sqlstate-p "22008" (sql-time-input "25:00:00" -1)))
      (dolist (c '(("12:34:56+02" "12:34:56+02") ("12:34:56-05:30" "12:34:56-05:30")
                   ("12:34:56Z" "12:34:56+00") ("01:02:03.5+00:00" "01:02:03.5+00")))
        (destructuring-bind (input expected) c
          (rove:ok (equal expected (sql-timetz-output (sql-timetz-input input -1 utc))))))
      ;; PostgreSQL timetz_cmp_internal breaks equal-UTC ties by zone-west descending.
      (let ((t-utc (sql-timetz-input "12:00:00+00" -1 utc))
            (t-p2 (sql-timetz-input "14:00:00+02" -1 utc))
            (t-later (sql-timetz-input "13:00:00+00" -1 utc)))
        (rove:ok (eql 0 (sql-timetz-compare t-utc t-utc)))
        (rove:ok (eql 1 (sql-timetz-compare t-utc t-p2)))
        (rove:ok (eql -1 (sql-timetz-compare t-p2 t-utc)))
        (rove:ok (eql -1 (sql-timetz-compare t-utc t-later))))
      (dolist (c '(("1 year 2 mons 3 days 04:05:06.5" "1 year 2 mons 3 days 04:05:06.5")
                   ("-2 days -03:04:05" "-2 days -03:04:05")
                   ("P1Y2M3DT4H5M6S" "1 year 2 mons 3 days 04:05:06")
                   ("PT30M" "00:30:00") ("P2W" "14 days")
                   ("P1DT2H3M4.5S" "1 day 02:03:04.5")
                   ("1-2" "1 year 2 mons") ("3 04:05:06" "3 days 04:05:06")
                   ("15 minutes" "00:15:00") ("2 hours ago" "-02:00:00") ("0" "00:00:00")))
        (destructuring-bind (input expected) c
          (rove:ok (equal expected (sql-interval-output (sql-interval-input input))) input)))
      (let ((iv (sql-interval-input "1 year 2 mons 3 days 04:05:06.789")))
        (rove:ok (equal "" (sql-interval-typmod-sql -1)))
        (dolist (c `((,(sql-interval-typmod 32767 2) "(2)"
                                                     "1 year 2 mons 3 days 04:05:06.79")
                     (,(sql-interval-typmod 4 #xffff) " year" "1 year")
                     (,(sql-interval-typmod 6 #xffff) " year to month" "1 year 2 mons")
                     (,(sql-interval-typmod 8 #xffff) " day" "1 year 2 mons 3 days")))
          (destructuring-bind (tm expected-sql expected-val) c
            (rove:ok (equal expected-sql (sql-interval-typmod-sql tm)))
            (rove:ok (equal expected-val
                            (sql-interval-output (sql-interval-adjust-typmod iv tm)))))))
      (rove:ok (signals-sqlstate-p "22007" (sql-interval-input "not an interval")))
      (rove:ok (signals-sqlstate-p "22007" (sql-interval-input "-P1DT2H3M4.5S")))
      (let ((ts (sql-timestamp-input "2024-02-29 12:34:56.123456" -1 t utc)))
        (rove:ok (eql ts (sql-timestamp-input "2024-02-29T12:34:56.123456Z" -1 t utc))))
      (rove:ok (eql (sql-timestamp-input "epoch" -1 t utc)
                    (sql-timestamp-input "1970-01-01 00:00:00+00:00" -1 t utc)))
      (rove:ok (eql #x7fffffffffffffff (sql-timestamp-input "infinity" -1 t utc)))
      (rove:ok (eql (- #x8000000000000000) (sql-timestamp-input "-infinity" -1 t utc)))
      (rove:ok (signals-sqlstate-p "22007" (sql-timestamp-input "bad-ts" -1 nil utc)))))

(rove:deftest sql-builtin-eval-coverage
    (dolist (c `(("SELECT abs(-5), sign(-3), mod(10, 3), power(2, 3), sqrt(16.0), cbrt(27.0)"
                  (5 -1.0d0 1 8.0d0 ,(make-sql-decimal 4000000000000000 15) 3.0000000000000004d0))
                 ("SELECT ceil(1.2), floor(1.8), round(1.567, 2), trunc(1.567, 1)"
                  (,(make-sql-decimal 2 0) ,(make-sql-decimal 1 0)
                                           ,(make-sql-decimal 157 2) ,(make-sql-decimal 15 1)))
                 ("SELECT exp(0.0), ln(1.0), log10(100.0)"
                  (,(make-sql-decimal 10000000000000000 16)
                   ,(make-sql-decimal 0 16)
                   ,(make-sql-decimal 20000000000000000 16)))
                 ("SELECT sin(0.0), cos(0.0), tan(0.0), asin(0.0), acos(1.0), atan(0.0), atan2(0.0, 1.0)"
                  (0.0d0 1.0d0 0.0d0 0.0d0 0.0d0 0.0d0 0.0d0))
                 ("SELECT degrees(0.0), radians(0.0), pi(), div(10, 3), factorial(5), gcd(12, 8), lcm(4, 6)"
                  (0.0d0 0.0d0 ,pi ,(make-sql-decimal 3 0) ,(make-sql-decimal 120 0) 4 12))
                 ("SELECT length('abc'), char_length('hé'), octet_length('hé'), bit_length('a')"
                  (3 2 3 8))
                 ("SELECT upper('ab'), lower('AB'), initcap('hello world'), left('abcd', 2), right('abcd', 2)"
                  ("AB" "ab" "Hello World" "ab" "cd"))
                 ("SELECT btrim('  a  '), ltrim('  a'), rtrim('a  '), strpos('abc', 'b'), position('b' in 'abc')"
                  ("a" "a" "a" 2 2))
                 ("SELECT overlay('Txxxxas' placing 'hom' from 2 for 4), concat('a', NULL, 'b')"
                  ("Thomas" "ab"))
                 ("SELECT concat_ws(',', 'a', NULL, 'b'), substr('abcd', 2, 2), starts_with('abc', 'a')"
                  ("a,b" "bc" t))
                 ("SELECT coalesce(NULL, 1, 2), nullif(1, 1), greatest(1, 3, 2), least(1, 3, 2)"
                  (1 ,+null+ 3 1))
                 ("SELECT array_length(ARRAY[1,2,3], 1), cardinality(ARRAY[1,2,3]), array_to_string(ARRAY[1,2], ',')"
                  (3 3 "1,2"))
                 ("SELECT pg_typeof(1), pg_typeof('a'::text)" (23 25))
                 ("SELECT (1 + 2) * (3 - 1) / 2, 10 % 3, -5, +5" (3 1 -5 5))
                 ("SELECT 1 = 1, 1 <> 2, 1 < 2, 1 <= 1, 2 > 1, 2 >= 2" (t t t t t t))
                 ("SELECT true AND false, true OR false, NOT false, true IS TRUE, false IS FALSE, NULL IS UNKNOWN"
                  (nil t t t t t))
                 ("SELECT 1 IS NOT DISTINCT FROM 1, 1 IS DISTINCT FROM 2, NULL IS NOT DISTINCT FROM NULL" (t t t))
                 ("SELECT 1 IN (1, 2, 3), 4 NOT IN (1, 2, 3), 2 BETWEEN 1 AND 3, 4 NOT BETWEEN 1 AND 3" (t t t t))
                 ("SELECT 'abc' || 'def', 'abc' LIKE 'a%c', 'abc' NOT LIKE 'z%', 'ABC' ILIKE 'a%'"
                  ("abcdef" t t t))
                 ("SELECT 'abc' SIMILAR TO 'a(b|d)c', 'abc' NOT SIMILAR TO 'z%'" (t t))
                 ("SELECT 'éx' SIMILAR TO '[é]_' ESCAPE 'ü', 'éx' SIMILAR TO '[üé]_' ESCAPE 'ü'" (t t))
                 ("SELECT CASE 2 WHEN 1 THEN 'a' WHEN 2 THEN 'b' ELSE 'c' END" ("b"))
                 ("SELECT CASE WHEN 1 > 2 THEN 'x' WHEN 2 > 1 THEN 'y' ELSE 'z' END" ("y"))
                 ("SELECT 1::int8, 1.5::float8, '123'::int4, 123::text, 't'::bool" (1 1.5d0 123 "123" t))
                 ("SELECT (ROW(1, 'a')).f1, (ROW(1, 'a')).f2" (1 "a"))
                 ("SELECT 1 << 2, 8 >> 1, 5 & 3, 5 | 2, 5 # 3, ~0" (4 4 1 7 6 -1))
                 ("SELECT trim(both 'x' from 'xxabxx'), trim(leading 'x' from 'xxab'), trim(trailing 'x' from 'abxx')"
                  ("ab" "ab" "ab"))
                 ("SELECT extract(year from date '2024-02-29'), extract(month from date '2024-02-29'), extract(day from date '2024-02-29')"
                  (,(make-sql-decimal 2024 0) ,(make-sql-decimal 2 0) ,(make-sql-decimal 29 0)))))
      (destructuring-bind (sql expected) c
        (let* ((stmt (first (parse-statements sql)))
               (actual (mapcar (lambda (tg)
                                 (eval-expr (analyze-expr (getf tg :expr) nil) nil))
                               (getf stmt :targets))))
          (rove:ok (equalp expected actual) sql)))))

(rove:deftest view-definition-deparser-roundtrip-coverage
    (dolist (sql '("SELECT 1 AS a, 2 AS b"
                   "SELECT CASE WHEN 1 = 1 THEN 10 ELSE 20 END AS c"
                   "SELECT COALESCE(NULL, 1, 2) AS x, NULLIF(1, 1) AS y"
                   "SELECT v.a, v.b FROM (VALUES (1, 'x'), (2, 'y')) AS v(a, b)"
                   "WITH c AS (SELECT 1 AS x UNION ALL SELECT 2 AS x) SELECT x FROM c ORDER BY x DESC NULLS LAST LIMIT 1 OFFSET 1"
                   "SELECT DISTINCT ON (x) x, y FROM (VALUES (1, 10), (1, 20), (2, 30)) AS t(x, y) ORDER BY x, y DESC"
                   "SELECT x, row_number() OVER (ORDER BY x), sum(x) OVER (ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) FROM (VALUES (1), (2)) AS t(x)"
                   "SELECT count(*) FILTER (WHERE x > 1) FROM (VALUES (1), (2), (3)) AS t(x)"
                   "SELECT x FROM (VALUES (1), (2)) AS t(x) INTERSECT SELECT x FROM (VALUES (2), (3)) AS u(x)"
                   "SELECT x FROM (VALUES (1), (2)) AS t(x) EXCEPT SELECT x FROM (VALUES (2)) AS u(x)"
                   "SELECT x FROM (VALUES (1), (2)) AS t(x) WHERE EXISTS (SELECT 1 WHERE t.x = 2)"
                   "SELECT x FROM (VALUES (1), (2)) AS t(x) WHERE x IN (1, 3)"
                   "SELECT ARRAY[1, 2, 3]::int4[] AS arr"
                   "SELECT a, b FROM (VALUES (1, 2)) AS t(a, b) GROUP BY a, b HAVING count(*) > 0"
                   "SELECT * FROM (VALUES (1, 'a')) AS l(id, v) LEFT JOIN (VALUES (1, 'b')) AS r(id, w) ON l.id = r.id"
                   "SELECT x FROM (VALUES (1), (2)) AS t(x) UNION SELECT x FROM (VALUES (2), (3)) AS u(x)"
                   "SELECT x FROM (VALUES (1), (2)) AS t(x) INTERSECT ALL SELECT x FROM (VALUES (2), (2)) AS u(x)"
                   "SELECT x FROM (VALUES (1), (2), (2)) AS t(x) EXCEPT ALL SELECT x FROM (VALUES (2)) AS u(x)"
                   "SELECT l.id, r.id FROM (VALUES (1), (2)) AS l(id) RIGHT JOIN (VALUES (2), (3)) AS r(id) ON l.id = r.id"
                   "SELECT l.id, r.id FROM (VALUES (1), (2)) AS l(id) FULL OUTER JOIN (VALUES (2), (3)) AS r(id) ON l.id = r.id"
                   "SELECT l.id, r.id FROM (VALUES (1)) AS l(id) CROSS JOIN (VALUES (2)) AS r(id)"
                   "SELECT x FROM (VALUES (1), (2), (3)) AS t(x) WHERE x BETWEEN 1 AND 2 AND x IS NOT NULL"
                   "SELECT x FROM (VALUES (1), (2)) AS t(x) WHERE x IS DISTINCT FROM NULL"
                   "SELECT s FROM (VALUES ('abc'), ('def')) AS t(s) WHERE s LIKE 'a%' OR s ILIKE 'D%'"
                   "SELECT x, sum(x) OVER (PARTITION BY x ORDER BY x RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) FROM (VALUES (1), (2)) AS t(x)"
                   "SELECT (SELECT max(y) FROM (VALUES (1), (2)) AS u(y) WHERE u.y <= t.x) FROM (VALUES (1), (2)) AS t(x)"
                   "SELECT x, string_agg(y, ',' ORDER BY y) FROM (VALUES (1, 'b'), (1, 'a')) AS t(x, y) GROUP BY x"
                   "SELECT x, array_agg(DISTINCT y ORDER BY y DESC) FROM (VALUES (1, 2), (1, 1), (1, 2)) AS t(x, y) GROUP BY x"
                   "SELECT x FROM (VALUES (1), (2)) AS t(x) WHERE x = ANY (ARRAY[1, 3])"
                   "SELECT ROW(1, 'a'), NOT (1 = 2), 1 + 2 * 3, abs(-4), lower('AB')"
                   "SELECT x FROM (VALUES (1, 2), (3, 4)) AS t(x, y) ORDER BY x + y DESC LIMIT 1"
                   "SELECT s.x FROM (SELECT 1 AS x UNION ALL SELECT 2 AS x) AS s(x) WHERE s.x > 0"))
      (let* ((ast (first (parse-statements sql)))
             (def (make-pg-view-definition :source sql :query ast))
             (prep (prepare-select-internal ast))
             (cols (map 'vector
                        (lambda (tg i)
                          (make-pg-column :name (or (getf tg :name) (format nil "col~d" i))
                                          :attnum i :type :text :typmod -1))
                        (getf prep :targets)
                        (loop for i from 1 to (length (getf prep :targets)) collect i)))
             (view (make-pg-class :name "v" :oid 99999 :columns cols :view-definition def)))
        (dolist (mode '(nil t :ordinary-view))
          (let ((rendered (render-bound-view-definition view def mode)))
            (rove:ok (and (stringp rendered) (plusp (length rendered)))
                     (format nil "mode=~s ~a" mode sql))
            (rove:ok (eq :select (getf (first (parse-statements rendered)) :type))
                     (format nil "reparse mode=~s ~a" mode sql)))))))

(cl-spec:defproperty drop-targets-keep-order-and-dependency-clause
    ((kind (range integer 0 3)) (action (range integer 0 2)) (guard boolean)
                                (n (range integer 1 32)))
  (:about parse-drop-targets)
  (:trials (:normal 120))
  (let* ((object (aref #("TABLE" "VIEW" "SEQUENCE" "INDEX") kind))
         (tag (aref #(:drop-table :drop-view :drop-sequence :drop-index) kind))
         (names (cons "if" (loop for i below n collect (format nil "obj~d" i))))
         (sql (format nil "DROP ~a ~:[~;IF EXISTS ~]~{\"~a\"~^, ~}~a"
                      object guard names (aref #("" " CASCADE" " RESTRICT") action)))
         (ast (first (parse-statements sql))))
    (and (eq tag (getf ast :type))
         (equal names (getf ast :names))
         (eq guard (getf ast :if-exists))
         (eq (= action 1) (getf ast :cascade)))))

(rove:deftest drop-clauses-reject-partial-and-conflicting-syntax
    (unit-check-property 'drop-targets-keep-order-and-dependency-clause)
  (dolist (sql '("DROP VIEW IF v" "DROP TABLE IF NOT EXISTS t"
                 "DROP SEQUENCE IF EXISTS a, b CASCADE RESTRICT"
                 "CREATE TABLE IF EXISTS t (i integer)"))
    (rove:ok (signals-sqlstate-p "42601" (parse-statements sql)) sql))
  (dolist (sql '("DROP INDEX CONCURRENTLY IF EXISTS a, b"
                 "DROP INDEX CONCURRENTLY IF EXISTS a CASCADE"))
    (rove:ok (signals-sqlstate-p "0A000" (parse-statements sql)) sql)))

(rove:deftest sql-grammar-statement-dispatch-coverage
    (dolist (c '(("CREATE TABLE t (id int PRIMARY KEY, name text NOT NULL DEFAULT '', CHECK (id > 0))" :create-table)
                 ("ALTER TABLE t ADD COLUMN extra int, DROP COLUMN name, RENAME COLUMN id TO tid" :alter-table)
                 ("DROP TABLE IF EXISTS t, t2 CASCADE" :drop-table)
                 ("CREATE UNIQUE INDEX idx ON t (id)" :create-index)
                 ("DROP INDEX IF EXISTS idx" :drop-index)
                 ("CREATE OR REPLACE VIEW v AS SELECT 1 AS a" :create-view)
                 ("DROP VIEW IF EXISTS v CASCADE" :drop-view)
                 ("ALTER SEQUENCE s RESTART WITH 20" :alter-sequence)
                 ("DROP SEQUENCE IF EXISTS s" :drop-sequence)
                 ("CREATE FUNCTION f(x int) RETURNS int LANGUAGE sql IMMUTABLE AS 'SELECT x + 1'" :create-function)
                 ("DROP FUNCTION IF EXISTS f(int)" :drop-function)
                 ("CREATE PUBLICATION p1 FOR TABLE t" :create-publication)
                 ("ALTER PUBLICATION p1 ADD TABLE t2" :alter-publication)
                 ("DROP PUBLICATION IF EXISTS p1" :drop-publication)
                 ("VACUUM (FULL, ANALYZE, FREEZE) t" :vacuum)
                 ("EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) SELECT 1" :explain)
                 ("TRUNCATE TABLE t" :truncate)
                 ("DEALLOCATE ALL" :deallocate)
                 ("SAVEPOINT sp1" :savepoint)
                 ("ROLLBACK TO SAVEPOINT sp1" :rollback-to-savepoint)
                 ("RELEASE SAVEPOINT sp1" :release-savepoint)
                 ("SET work_mem = '16MB'" :set)
                 ("SHOW work_mem" :show)
                 ("RESET ALL" :reset)
                 ("COMMIT" :commit)
                 ("DO 'BEGIN NULL; END'" :do)))
      (destructuring-bind (sql expected-type) c
        (rove:ok (eq expected-type (getf (first (parse-statements sql)) :type)) sql))))

(rove:deftest sql-datetime-arithmetic-and-output-coverage
    (let* ((utc (sql-load-timezone "UTC"))
           (ts (sql-timestamp-input "2024-02-29 12:34:56.5" -1 nil utc))
           (tstz (sql-timestamp-input "2024-02-29 12:34:56.5+00" -1 t utc))
           (d (sql-date-input "2024-02-29"))
           (iv1 (sql-interval-input "1 year 2 mons 3 days 04:05:06"))
           (iv2 (sql-interval-input "2 mons 1 day 01:00:00")))
      (rove:ok (equal "2024-02-29 12:34:56.5" (sql-timestamp-output ts nil utc :iso :mdy)))
      (rove:ok (equal "2024-02-29 12:34:56.5+00" (sql-timestamp-output tstz t utc :iso :mdy)))
      (rove:ok (equal "infinity" (sql-timestamp-output #x7fffffffffffffff nil utc :iso :mdy)))
      (rove:ok (equal "-infinity" (sql-timestamp-output (- #x8000000000000000) nil utc :iso :mdy)))
      (rove:ok (eql d (sql-timestamp-to-date (sql-date-to-timestamp d))))
      (rove:ok (equal "1 year 4 mons 4 days 05:05:06" (sql-interval-output (sql-interval-add iv1 iv2 nil))))
      (rove:ok (equal "1 year 2 days 03:05:06" (sql-interval-output (sql-interval-add iv1 iv2 t))))
      (rove:ok (equal "infinity" (sql-interval-output (sql-interval-add (sql-interval-infinity 1) iv1 nil))))
      (rove:ok (equal "2 years 4 mons 6 days 08:10:12" (sql-interval-output (sql-interval-scale iv1 2.0d0 nil))))
      (rove:ok (equal "00:30:00" (sql-interval-output (sql-interval-scale (sql-interval-input "1 hour") 2.0d0 t))))
      (rove:ok (signals-sqlstate-p "22012" (sql-interval-scale iv1 0.0d0 t)))
      (rove:ok (equal "2024-03-01 13:34:56.5"
                      (sql-timestamp-output (sql-timestamp-add-interval ts (sql-interval-input "1 day 1 hour") nil)
                                            nil utc :iso :mdy)))
      (rove:ok (equal "2024-02-28 11:34:56.5+00"
                      (sql-timestamp-output (sql-timestamptz-add-interval tstz (sql-interval-input "1 day 1 hour") t utc)
                                            t utc :iso :mdy)))
      (rove:ok (equal "2024-03-01 12:34:56.5"
                      (sql-timestamp-output (sql-temporal-arithmetic "+" ts (sql-interval-input "1 day") :timestamp :interval utc)
                                            nil utc :iso :mdy)))))

(rove:deftest plpgsql-control-flow-coverage
    (let ((*backend* (make-backend)))
      (rove:ok
       (progn
         (run-plpgsql-block
          nil
          (compile-do-source
           "DECLARE
          acc integer := 0;
          i integer;
        BEGIN
          FOR i IN 1..5 LOOP
            IF i = 2 THEN CONTINUE; END IF;
            IF i = 5 THEN EXIT; END IF;
            acc := acc + i;
          END LOOP;
          IF acc <> 8 THEN RAISE 'bad forward loop: %', acc; END IF;
          IF acc = 0 THEN
            acc := -1;
          ELSIF acc = 8 THEN
            acc := acc + 10;
          ELSE
            acc := -2;
          END IF;
          IF acc <> 18 THEN RAISE 'bad case: %', acc; END IF;
          FOR i IN REVERSE 3..1 LOOP
            acc := acc + i;
          END LOOP;
          IF acc <> 24 THEN RAISE 'bad reverse loop: %', acc; END IF;
          BEGIN
            acc := 1 / 0;
          EXCEPTION WHEN division_by_zero THEN
            acc := 99;
          END;
          IF acc <> 99 THEN RAISE 'bad exception handler: %', acc; END IF;
          RAISE NOTICE 'ok=%', acc;
        END"))
         t))))

(rove:deftest explain-text-and-json-coverage
    (let ((*explain-estimates-p* t)
          (*query-plan-instrumentation-p* :timing))
      (dolist (sql '("SELECT x, y FROM (VALUES (1, 'a'), (2, 'b')) AS t(x, y) ORDER BY x DESC LIMIT 1"
                     "SELECT count(*), sum(x) FROM (VALUES (1), (2), (3)) AS t(x)"
                     "SELECT l.id, r.v FROM (VALUES (1), (2)) AS l(id) LEFT JOIN (VALUES (1, 'a')) AS r(id, v) ON l.id = r.id"
                     "SELECT x, row_number() OVER (ORDER BY x) FROM (VALUES (1), (2)) AS t(x)"
                     "WITH c AS (SELECT 1 AS x UNION ALL SELECT 2 AS x) SELECT x FROM c"
                     "SELECT x FROM (VALUES (1), (2)) AS t(x) GROUP BY x HAVING count(*) > 0"))
        (let* ((plan (plan-select-query (first (parse-statements sql))))
               (rels (getf (query-plan-prepared plan) :relations)))
          (map-query-plan-rows plan rels (lambda (row) (declare (ignore row))))
          (let ((txt (format-query-plan plan rels t 0.1d0))
                (jsn (format-query-plan-json plan rels t t 0.1d0 0.05d0)))
            (rove:ok (and (stringp txt) (search "actual" txt) (search "rows=" txt))
                     sql)
            (rove:ok (and (stringp jsn) (search "\"Plan\":" jsn) (search "\"Node Type\":" jsn)
                          (search "\"Actual Rows\":" jsn) (search "\"Execution Time\":" jsn))
                     sql))))))

(rove:deftest startup-config-parsing-coverage
    (dolist (c '(("on" t) ("off" nil) ("true" t) ("false" nil) ("yes" t)
                 ("no" nil) ("1" t) ("0" nil) ("t" t) ("f" nil)))
      (destructuring-bind (input expected) c
        (rove:ok (eq expected (startup-parse-boolean-setting input)) input)))
  (rove:ok (handler-case (progn (startup-parse-boolean-setting " on ") nil) (error () t)))
  (rove:ok (= 16384 (startup-parse-integer-setting "work_mem" "16MB" 64 1000000 :kilobytes)))
  (rove:ok (= 1024 (startup-parse-integer-setting "work_mem" "1024kB" 64 1000000 :kilobytes)))
  (rove:ok (= 5000 (startup-parse-integer-setting "statement_timeout" "5s" 0 1000000 :milliseconds)))
  (rove:ok (= 120000 (startup-parse-integer-setting "statement_timeout" "2min" 0 1000000 :milliseconds)))
  (rove:ok (= 3600 (startup-parse-integer-setting "archive_timeout" "1h" 0 100000 :seconds)))
  (rove:ok (= 1024 (startup-parse-integer-setting "max_wal_size" "1GB" 2 1000000 :megabytes)))
  (rove:ok (= 128 (startup-parse-integer-setting "x" "1MB" 0 10000 :xblocks)))
  (rove:ok (handler-case (progn (startup-parse-integer-setting "work_mem" "1" 64 1000 :kilobytes) nil) (error () t)))
  (rove:ok (handler-case (progn (startup-parse-integer-setting "work_mem" "1yz" 0 1000 :kilobytes) nil) (error () t)))
  (dolist (input '("minimal" "replica" "logical"))
    (rove:ok (equal input (startup-parse-wal-level input)) input))
  (rove:ok (eq :latest (startup-parse-recovery-timeline "latest")))
  (rove:ok (eq :current (startup-parse-recovery-timeline "current")))
  (rove:ok (= 3 (startup-parse-recovery-timeline "3")))
  (rove:ok (startup-config-name-p "work_mem"))
  (rove:ok (startup-config-name-p "custom.opt"))
  (rove:ng (startup-config-name-p "1bad"))
  (rove:ok (equal "ok\\x7fbad"
                  (guc-clean-ascii-octets (string->bytes (format nil "ok~cbad" (code-char 127))))))
  (rove:ok (equal "logical" (startup-normalize-setting "wal_level" "logical")))
  (rove:ok (equal "on" (startup-normalize-setting "synchronous_commit" "on")))
  (rove:ok (equal "always" (startup-normalize-setting "archive_mode" "always")))
  (rove:ok (equal "replica" (startup-setting-text "wal_level" "replica")))
  (rove:ok (equal "on" (startup-setting-text "archive_mode" "on"))))

(rove:deftest builtins-and-eval-expression-coverage
    ;; Encoding name/ID mapping.
    (rove:ok (= 6 (sql-encoding-id "UTF8")))
  (rove:ok (= 6 (sql-encoding-id "utf-8")))
  (rove:ok (= 6 (sql-encoding-id "UNICODE")))
  (rove:ok (= 8 (sql-encoding-id "LATIN1")))
  (rove:ok (= 19 (sql-encoding-id "win1258")))
  (rove:ok (= -1 (sql-encoding-id "no-such-encoding")))
  (rove:ok (equal "UTF8" (sql-database-encoding-name)))
  (rove:ok (equal "UTF8" (sql-encoding-name 6)))
  (rove:ok (equal "" (sql-encoding-name -1)))

  ;; INET hash bytes, set_masklen, netmask, hostmask, broadcast.
  (let ((v4 (make-sql-inet :address #(192 168 1 42) :prefix 24))
        (v6 (make-sql-inet :address #(32 1 13 184 0 0 0 0 0 0 0 0 0 0 0 1) :prefix 64)))
    (rove:ok (equalp #(2 24 192 168 1 42) (sql-inet-hash-bytes v4)))
    (let ((b (sql-inet-hash-bytes v6)))
      (rove:ok (= 18 (length b)))
      (rove:ok (= 3 (aref b 0)))
      (rove:ok (= 64 (aref b 1))))
    (rove:ok (equalp (make-sql-inet :address #(192 168 1 42) :prefix 16)
                     (sql-inet-set-masklen v4 16)))
    (rove:ok (equalp (make-sql-inet :address #(192 168 1 42) :prefix 32)
                     (sql-inet-set-masklen v4 -1)))
    (rove:ok (signals-sqlstate-p "22023" (sql-inet-set-masklen v4 33)))
    (rove:ok (equalp (make-sql-inet :address #(255 255 255 0) :prefix 32)
                     (sql-inet-mask v4 :netmask)))
    (rove:ok (equalp (make-sql-inet :address #(0 0 0 255) :prefix 32)
                     (sql-inet-mask v4 :hostmask)))
    (rove:ok (equalp (make-sql-inet :address #(192 168 1 255) :prefix 24)
                     (sql-inet-mask v4 :broadcast))))

  ;; OVERLAPS endpoint semantics including reversed endpoints and NULLs.
  (rove:ok (eq t (sql-overlaps-linear 1 5 3 7)))
  (rove:ok (eq t (sql-overlaps-linear 5 1 7 3)))
  (rove:ok (eq nil (sql-overlaps-linear 1 3 3 5)))
  (rove:ok (eq t (sql-overlaps-linear 2 2 1 3)))
  (rove:ok (eq +null+ (sql-overlaps-linear +null+ +null+ 1 2)))
  (rove:ok (eq +null+ (sql-overlaps-linear 1 +null+ 2 3)))
  (rove:ok (eq +null+ (sql-overlaps-linear 1 +null+ 2 2)))
  (rove:ok (eq +null+ (sql-overlaps-linear 1 2 3 +null+)))
  (rove:ok (eq t (sql-overlaps-linear 1 5 3 +null+)))

  ;; Window RANGE in-range helpers for timetz, interval, and timestamp.
  (let ((tz1 (make-sql-timetz 3600000000 0))
        (tz2 (make-sql-timetz 7200000000 0))
        (tz9 (make-sql-timetz 18000000000 0))
        (off (make-sql-interval 0 0 3600000000))
        (neg (make-sql-interval 0 0 -1000)))
    (rove:ok (eq t (sql-timetz-in-range tz1 tz2 off t nil)))
    (rove:ok (eq t (sql-timetz-in-range tz2 tz1 off nil t)))
    (rove:ok (eq nil (sql-timetz-in-range tz9 tz1 off nil t)))
    (rove:ok (signals-sqlstate-p "22013" (sql-timetz-in-range tz1 tz2 neg nil t))))
  (let ((iv1 (make-sql-interval 0 1 0))
        (iv2 (make-sql-interval 0 2 0))
        (iv4 (make-sql-interval 0 4 0))
        (iv-off (make-sql-interval 0 1 0)))
    (rove:ok (eq t (sql-interval-in-range iv1 iv2 iv-off t nil)))
    (rove:ok (eq t (sql-interval-in-range iv1 iv2 iv-off nil t)))
    (rove:ok (eq nil (sql-interval-in-range iv4 iv2 iv-off nil t))))
  (let ((ts-off (make-sql-interval 0 0 1000))
        (ts-neg (make-sql-interval 0 0 -1)))
    (rove:ok (eq t (sql-timestamp-in-range 500 1000 ts-off t nil)))
    (rove:ok (eq t (sql-timestamp-in-range 1500 1000 ts-off nil t)))
    (rove:ok (eq nil (sql-timestamp-in-range 2500 1000 ts-off nil t)))
    (rove:ok (signals-sqlstate-p "22013" (sql-timestamp-in-range 500 1000 ts-neg nil t))))

  ;; sql-array-dims and sql-array-lower.
  (let ((a2d (make-sql-array :element-type-id :int4 :elements #(1 2 3 4)
                             :dimensions '(2 2) :lower-bounds '(3 5)))
        (empty (make-sql-array :element-type-id :int4 :elements #()
                               :dimensions nil :lower-bounds nil)))
    (rove:ok (equal "[3:4][5:6]" (sql-array-dims a2d)))
    (rove:ok (eq +null+ (sql-array-dims empty)))
    (rove:ok (equal "[0:1]" (sql-array-dims #(10 20))))
    (rove:ok (= 3 (sql-array-lower a2d 1)))
    (rove:ok (= 5 (sql-array-lower a2d 2)))
    (rove:ok (eq +null+ (sql-array-lower a2d 3)))
    (rove:ok (= 0 (sql-array-lower #(10 20) 1)))
    (rove:ok (eq +null+ (sql-array-lower #(10 20) 2))))

  ;; sql-random-numeric and sql-random-integer with isolated PRNG state.
  (let ((*sql-prng-state* nil))
    (sql-setseed 0.25d0)
    (rove:ok (equalp (make-sql-decimal 500 2)
                     (sql-random-numeric (make-sql-decimal 500 2) (make-sql-decimal 500 2))))
    (let ((r (sql-random-numeric (make-sql-decimal 10 1) (make-sql-decimal 20 1))))
      (rove:ok (= 1 (sql-numeric-scale r)))
      (rove:ok (<= 1 (sql-numeric-rational r) 2)))
    (rove:ok (signals-sqlstate-p "22023"
                                 (sql-random-numeric :numeric-nan (make-sql-decimal 1 0))))
    (rove:ok (signals-sqlstate-p "22023"
                                 (sql-random-numeric (make-sql-decimal 1 0) :numeric-positive-infinity)))
    (rove:ok (signals-sqlstate-p "22023"
                                 (sql-random-numeric (make-sql-decimal 5 0) (make-sql-decimal 1 0))))
    (let ((ri (sql-random-integer 10 20)))
      (rove:ok (<= 10 ri 20)))
    (rove:ok (signals-sqlstate-p "22023" (sql-random-integer 20 10)))
    (rove:ok (signals-sqlstate-p "22023" (sql-random-integer +int4-min+ 0 +int4-min+))))

  ;; sql-byte-bit-operation for both bytea and bit strings (copy-on-write + bounds errors).
  (let* ((orig (make-array 2 :element-type '(unsigned-byte 8) :initial-contents '(#x0f #x00)))
         (updated-byte (sql-set-byte orig 1 #xab))
         (updated-bit (sql-bytea-set-bit orig 8 1)))
    (rove:ok (= #x0f (sql-get-byte orig 0)))
    (rove:ok (= #x00 (sql-get-byte orig 1)))
    (rove:ok (= #xab (sql-get-byte updated-byte 1)))
    (rove:ok (= 1 (sql-bytea-get-bit updated-bit 8)))
    (rove:ok (= 0 (sql-bytea-get-bit orig 8)))
    (rove:ok (signals-sqlstate-p "2202E" (sql-get-byte orig 2)))
    (rove:ok (signals-sqlstate-p "22023" (sql-bytea-set-bit orig 0 2))))
  (let* ((bits "1010")
         (flipped (sql-bit-set-bit bits 1 1)))
    (rove:ok (= 1 (sql-bit-get-bit bits 0)))
    (rove:ok (= 0 (sql-bit-get-bit bits 1)))
    (rove:ok (equal "1110" flipped))
    (rove:ok (equal "1010" bits))
    (rove:ok (signals-sqlstate-p "2202E" (sql-bit-get-bit bits 4)))))

(rove:deftest stored-routine-dml-deparser-coverage
    (with-test-catalog (db :database "postgres" :oid 1)
      (let* ((pk (make-pg-index :oid 50010 :name "items_pkey" :table-oid 50001 :relfilenode 50010
                                :columns '(1) :unique-p t :primary-p t :constraint-p t :constraint-oid 50011
                                :ready-p t :valid-p t :live-p t))
             (table (make-pg-class
                     :name "items" :oid 50001
                     :indexes '(50010)
                     :columns (vector (make-pg-column :name "id" :attnum 1 :type :int4 :typmod -1)
                                      (make-pg-column :name "label" :attnum 2 :type :text :typmod -1)
                                      (make-pg-column :name "qty" :attnum 3 :type :int4 :typmod -1))))
             (src-table (make-pg-class
                         :name "src_items" :oid 50002
                         :columns (vector (make-pg-column :name "id" :attnum 1 :type :int4 :typmod -1)
                                          (make-pg-column :name "label" :attnum 2 :type :text :typmod -1)
                                          (make-pg-column :name "qty" :attnum 3 :type :int4 :typmod -1))))
             (stmts (append
                     (parse-statements "INSERT INTO public.items (id, label, qty) VALUES ($1, $2, $3) RETURNING id")
                     (parse-statements "INSERT INTO public.items (id, label, qty) SELECT id, label, qty FROM public.src_items")
                     (parse-statements "INSERT INTO public.items (id, label, qty) VALUES ($1, $2, $3) ON CONFLICT (id) DO UPDATE SET qty = items.qty + EXCLUDED.qty")
                     (parse-statements "INSERT INTO public.items (id, label, qty) VALUES ($1, $2, $3) ON CONFLICT (id) DO NOTHING")
                     (parse-statements "UPDATE public.items SET qty = qty + $3, label = $2 WHERE id = $1 RETURNING qty")
                     (parse-statements "DELETE FROM public.items WHERE id = $1 RETURNING label")
                     (parse-statements "MERGE INTO public.items AS t USING public.src_items AS s ON t.id = s.id WHEN MATCHED THEN UPDATE SET qty = s.qty WHEN NOT MATCHED THEN INSERT (id, label, qty) VALUES (s.id, s.label, s.qty)")))
             (body (make-pg-sql-routine-body :syntax (list :atomic stmts)))
             (routine (make-pg-routine :oid 60001 :schema "public" :name "f_items"
                                       :argument-types '(:int4 :text :int4)
                                       :argument-names '("p_id" "p_label" "p_qty")
                                       :result-type :void :language :sql
                                       :sql-body body)))
        (setf (gethash "items" (database-tables db)) table
              (gethash "items_pkey" (database-indexes db)) pk
              (gethash "src_items" (database-tables db)) src-table)
        (let ((rendered (render-stored-sql-routine-body routine)))
          (rove:ok (and (stringp rendered) (search "BEGIN ATOMIC" rendered)))
          ;; Parameter names must be resolved, with no raw positional placeholders left.
          (dolist (expected '("f_items.p_id" "f_items.p_label" "f_items.p_qty"
                              "RETURNING items.id" "RETURNING items.qty" "RETURNING items.label"
                              "SELECT r0_1.\"id\" AS \"id\"" "FROM public.\"src_items\""
                              "ON CONFLICT" "DO UPDATE SET qty = (items.qty + excluded.qty)"
                              "DO NOTHING"
                              "UPDATE items SET label = f_items.p_label, qty = (items.qty + f_items.p_qty)" "DELETE FROM items"
                              "MERGE INTO items" "AS dml_source"
                              "WHEN MATCHED" "WHEN NOT MATCHED" "END"))
            (rove:ok (search expected rendered) (format nil "missing ~s" expected)))
          (dolist (placeholder '("$1" "$2" "$3"))
            (rove:ok (null (search placeholder rendered))
                     (format nil "unexpected placeholder ~s" placeholder))))

        ;; :return single-expression routine body and simple SELECT parameter body.
        (let* ((ret-body (make-pg-sql-routine-body
                          :syntax (list :return (list (list :type :return
                                                            :query (first (parse-statements "SELECT $1 + 1")))))))
               (ret-routine (make-pg-routine :oid 60002 :schema "public" :name "f_inc"
                                             :argument-types '(:int4)
                                             :argument-names '("x")
                                             :result-type :int4 :language :sql
                                             :sql-body ret-body))
               (ret-sql (render-stored-sql-routine-body ret-routine)))
          (rove:ok (equal "RETURN (x + 1)" ret-sql)))
        (let* ((sel-body (make-pg-sql-routine-body
                          :syntax (list :atomic (parse-statements "SELECT $1"))))
               (sel-routine (make-pg-routine :oid 60003 :schema "public" :name "f_id"
                                             :argument-types '(:int4)
                                             :argument-names '("x")
                                             :result-type :int4 :language :sql
                                             :sql-body sel-body))
               (sel-sql (render-stored-sql-routine-body sel-routine)))
          (rove:ok (and (stringp sel-sql) (search "SELECT x;" sel-sql)))))))
