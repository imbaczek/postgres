;;;; cte-tests.lisp -- shared demand-driven query producers and WITH scope.
(in-package #:pg)

(rove:deftest cte-filter-pushdown-rewrites-only-local-column-operands
    (let* ((column '(:col 3 :type :int4))
           (foreign '(:col 99 :type :int4))
           (literal (list :const foreign :type :text))
           (source '(:const 17 :type :int4))
           (targets (list (list :expr source)))
           (definition (make-sql-cte :prepared (list :targets targets)))
           (relation (list :offset 2 :width 1 :cte definition))
           (filter (list :func "lower" (list column literal) :type :text :saved foreign)))
      (rove:ok (cte-reference-filter-p filter relation))
      (rove:ok (not (cte-reference-filter-p foreign relation)))
      (rove:ok (not (cte-reference-filter-p '(:func "nextval" nil) relation)))
      (rove:ok (not (cte-reference-filter-p (list :outer-ref 1 column) relation)))
      (let ((rewritten (substitute-query-output-columns filter relation targets)))
        (rove:ok (equal (first (third rewritten)) source))
        (rove:ok (not (eq (first (third rewritten)) source)))
        (rove:ok (eq (second (second (third rewritten))) foreign))
        (rove:ok (eq (getf (cdddr rewritten) :saved) foreign)))))

(rove:deftest cte-volatility-inspection-preserves-prepared-expression-storage
    (let* ((volatile '(:func "nextval" nil :type :int8))
           (outer (list :outer-ref 1 volatile))
           (predicate (list :bool t))
           (order (list (cons predicate :asc)))
           (prepared (list :where predicate :targets (list (list :expr outer)) :order order)))
      (rove:ok (not (cte-query-volatile-p prepared)))
      (rove:ok (eq predicate (getf prepared :where)))
      (rove:ok (eq order (getf prepared :order)))
      (rove:ok (cte-expression-volatile-p outer))
      (rove:ok (cte-query-volatile-p
                (list :set-operation :union
                      :left prepared
                      :right (list :targets (list (list :expr volatile))))))))

(rove:deftest cte-volatility-follows-executable-operands-and-subqueries
    (let* ((volatile '(:func "nextval" nil :type :int8))
           (literal (list :const volatile :type :text))
           (stable (list :set-func "pg_get_publication_tables" (list literal)
                         :type :record :saved volatile)))
      (rove:ok (not (cte-expression-volatile-p literal)))
      (rove:ok (not (cte-expression-volatile-p stable)))
      (rove:ok (cte-expression-volatile-p
                (list :set-func "pg_get_publication_tables" (list volatile))))
      (rove:ok (cte-expression-volatile-p
                (list :subplan (make-sql-subplan :test volatile))))
      (rove:ok (cte-expression-volatile-p
                (list :subplan
                      (make-sql-subplan :prepared (list :targets (list (list :expr volatile)))))))
      (rove:ok (not (cte-query-volatile-p (list :targets (list (list :expr stable))))))
      (rove:ok (cte-query-volatile-p (list :window-validation-keys (list volatile))))))

(cl-spec:defproperty cte-replay-readers-share-prefix
    ((size (range integer 0 20)) (schedule (range integer 0 1048575)))
  (:about make-query-replay-reader)
  (:trials (:normal 300))
  (let* ((produced 0)
         (producer (make-sql-iterator
                    (lambda ()
                      (if (< produced size)
                          (values (incf produced) t)
                          (values nil nil)))))
         (store (make-query-replay-store producer))
         (readers (list (make-query-replay-reader store) (make-query-replay-reader store)))
         (positions (vector 0 0)))
    (unwind-protect
         (loop for turn below (* 2 (1+ size))
               for index = (if (logbitp (mod turn 20) schedule) 1 0)
               always
               (multiple-value-bind (value present) (sql-iterator-next (nth index readers))
                 (let ((expected (min size (1+ (aref positions index)))))
                   (prog1 (and (eql present (< (aref positions index) size))
                               (or (not present) (= value expected))
                               (<= produced (max expected (aref positions (- 1 index)))))
                     (when present (incf (aref positions index)))))))
      (mapc #'close-sql-iterator readers)
      (close-query-replay-store store))))

(cl-spec:defproperty sealed-spool-readers-preserve-independent-order
    ((size (range integer 0 20)) (schedule (range integer 0 1048575))
                                 (disk (range integer 0 1)))
  (:about adopt-sealed-query-row-spool)
  (:trials (:normal 100))
  (let ((*query-temp-directory* (uiop:temporary-directory)))
    (with-query-temp-files ()
                           (let* ((spool (make-query-row-spool (if (zerop disk) 100000 1)))
                                  (expected (loop for i below size
                                                  collect (vector i (format nil "row-~d" i))))
                                  (store nil))
                             (unwind-protect
                                  (progn
                                    (dolist (row expected) (query-row-spool-append spool row))
                                    (query-row-spool-seal spool)
                                    (let ((*datum-origin-capture* t))
                                      (setf store (adopt-sealed-query-row-spool spool)))
                                    (let ((readers (list (make-query-replay-reader store)
                                                         (make-query-replay-reader store)))
                                          (positions (vector 0 0)))
                                      (labels ((check-next (index)
                                                 (multiple-value-bind (value present)
                                                     (sql-iterator-next (nth index readers))
                                                   (let ((position (aref positions index)))
                                                     (prog1 (and (eql present (< position size))
                                                                 (or (not present)
                                                                     (equalp value (nth position expected))))
                                                       (when present (incf (aref positions index))))))))
                                        (unwind-protect
                                             (and (loop for turn below (* 2 (1+ size))
                                                        for index = (if (logbitp (mod turn 20) schedule) 1 0)
                                                        always (check-next index))
                                                  (loop for index below 2
                                                        always (loop repeat (1+ size)
                                                                     always (check-next index))))
                                          (mapc #'close-sql-iterator readers)))))
                               (when store (close-query-replay-store store)))))))

(rove:deftest sealed-spool-readers-match-generated-interleaving
    (unit-check-property 'sealed-spool-readers-preserve-independent-order))

(rove:deftest sealed-spool-adoption-owns-rows-and-cleanup
    (let ((*query-temp-directory* (uiop:temporary-directory)))
      (with-query-temp-files ()
                             (dolist (limit '(1 100000))
                               (let* ((spool (make-query-row-spool limit))
                                      (bytes (make-array 3 :element-type '(unsigned-byte 8)
                                                           :initial-contents '(1 2 3))))
                                 (rove:ok (handler-case (progn (adopt-sealed-query-row-spool spool) nil)
                                            (error () t))
                                          "an unsealed spool cannot be adopted")
                                 (query-row-spool-append spool (vector bytes))
                                 (query-row-spool-seal spool)
                                 (let* ((path (query-row-spool-pathname spool))
                                        (store (adopt-sealed-query-row-spool spool))
                                        (first-reader (make-query-replay-reader store))
                                        (second-reader (make-query-replay-reader store)))
                                   (unwind-protect
                                        (progn
                                          (rove:ok (handler-case (progn (adopt-sealed-query-row-spool spool) nil)
                                                     (error () t))
                                                   "a spool cannot be adopted twice")
                                          (multiple-value-bind (row present) (sql-iterator-next first-reader)
                                            (rove:ok present)
                                            (setf (aref (aref row 0) 0) 9))
                                          (close-sql-iterator first-reader)
                                          (multiple-value-bind (row present) (sql-iterator-next second-reader)
                                            (rove:ok present)
                                            (rove:ok (equalp (aref row 0) bytes)
                                                     "another reader receives an independent copy"))
                                          (multiple-value-bind (row present) (sql-iterator-next second-reader)
                                            (declare (ignore row))
                                            (rove:ok (not present))))
                                     (close-query-replay-store store)
                                     (close-query-replay-store store))
                                   (when path
                                     (rove:ok (not (probe-file path))
                                              "closing the adopted store removes its spill file"))))))))

(rove:deftest sealed-spool-adoption-failure-owns-the-right-resource
    (let ((*query-temp-directory* (uiop:temporary-directory)))
      (with-query-temp-files ()
                             (let* ((spool (make-query-row-spool))
                                    (constructor (symbol-function '%make-query-replay-store)))
                               (query-row-spool-append spool (vector "kept"))
                               (query-row-spool-seal spool)
                               (unwind-protect
                                    (progn
                                      (setf (symbol-function '%make-query-replay-store)
                                            (lambda (&rest arguments)
                                              (declare (ignore arguments))
                                              (error "injected constructor failure")))
                                      (rove:ok (handler-case (progn (adopt-sealed-query-row-spool spool) nil)
                                                 (error () t))))
                                 (setf (symbol-function '%make-query-replay-store) constructor))
                               (let* ((store (adopt-sealed-query-row-spool spool))
                                      (reader (make-query-replay-reader store)))
                                 (unwind-protect
                                      (multiple-value-bind (row present) (sql-iterator-next reader)
                                        (rove:ok present)
                                        (rove:ok (equalp row #("kept"))
                                                 "constructor failure leaves the original spool usable"))
                                   (close-query-replay-store store))))
                             (let ((spool (make-query-row-spool)))
                               (query-row-spool-append spool (vector "broken"))
                               (query-row-spool-seal spool)
                               (setf (cdr (query-row-spool-rows spool)) :invalid-tail)
                               (rove:ok (handler-case (progn (adopt-sealed-query-row-spool spool) nil)
                                          (error () t)))
                               (rove:ok (null (query-row-spool-rows spool))
                                        "indexing failure closes the claimed store")
                               (rove:ok (handler-case (progn (adopt-sealed-query-row-spool spool) nil)
                                          (error () t))
                                        "a consumed spool cannot be adopted again")))))

(rove:deftest cte-replay-generated-interleaving
    (unit-check-property 'cte-replay-readers-share-prefix))

(cl-spec:defproperty conjunctions-preserve-source-order
    ((width (range integer 0 128)) (split (range integer 0 128)))
  (:about and-qual conjoin-quals where-conjuncts)
  (:trials (:normal 130))
  (let* ((terms (loop for index below width
                      collect (list :or (list :bool (oddp index)) (list :col index))))
         (cut (min split width))
         (left (conjoin-quals (subseq terms 0 cut)))
         (right (reduce (lambda (term rest) (if rest (and-qual term rest) term))
                        (nthcdr cut terms) :from-end t :initial-value nil))
         (tree (if right (and-qual left right) left))
         (before (copy-tree tree))
         (result (where-conjuncts tree)))
    (and (= width (length result))
         (every #'eq terms result)
         (equal (conjoin-quals result '(:bool t))
                (reduce (lambda (a b) (list :and a b :type :bool :typmod -1))
                        terms :initial-value '(:bool t)))
         (progn (when result (setf (first result) :changed)) (equal before tree)))))

(rove:deftest query-filters-keep-their-original-terms
    (unit-check-property 'conjunctions-preserve-source-order)
  (let ((terms (loop for i below 4096 collect (list :col i))))
    (rove:ok (equal terms (where-conjuncts (conjoin-quals terms)))))
  (rove:ok (equal '((:bool t)) (where-conjuncts '(:and nil (:and (:bool t) nil))))))

(rove:deftest cte-basic-query-results
    (dolist (case '(("WITH q AS (SELECT 7 AS x) SELECT x FROM q" ((7)))
                    ("WITH q(x) AS (SELECT 7) SELECT a.x,b.x FROM q a CROSS JOIN q b" ((7 7)))
                    ("WITH q AS (SELECT 7 AS x),r AS (SELECT x+1 AS y FROM q) SELECT y FROM r" ((8)))
                    ("WITH q AS (SELECT 1 AS x) SELECT (WITH q AS (SELECT 2 AS x) SELECT x FROM q),x FROM q" ((2 1)))
                    ("WITH q AS MATERIALIZED (SELECT 10/(2-d.x) AS x FROM (SELECT 1 AS x UNION ALL SELECT 2) d) SELECT x FROM q LIMIT 1" ((10)))))
      (rove:ok (equal (subquery-test-rows (first case)) (second case)) (first case))))

(rove:deftest cte-pushdown-respects-offset-without-limit
    (dolist (offset '(0 1 4))
      (let* ((sql (format nil "WITH s AS NOT MATERIALIZED
                                  (SELECT i AS n FROM generate_series(1,4) g(i) ORDER BY i OFFSET ~d)
                               SELECT n FROM s WHERE n > 1 ORDER BY n" offset))
             (plan (plan-select-query (first (parse-statements sql))))
             (reference (first (query-plan-cte-reference-plans plan))))
        (rove:ok (eq :limit (first (query-plan-physical reference))))
        (rove:ok (not (find :filter (collect-query-plan-nodes (query-plan-physical reference)) :key #'first)))
        (rove:ok (equal (if (= offset 4) nil '((2) (3) (4)))
                        (subquery-test-rows sql)) sql))))

(rove:deftest cte-cursors-cover-existing-select-operators
    (dolist (sql '("SELECT d.x FROM (SELECT 3 AS x UNION ALL SELECT 1 UNION ALL SELECT 2) d ORDER BY d.x LIMIT 2"
                   "SELECT sum(d.x),count(*) FROM (SELECT 1 AS x UNION ALL SELECT 2) d"
                   "SELECT d.x,count(*) FROM (SELECT 1 AS x UNION ALL SELECT 1 UNION ALL SELECT 2) d GROUP BY d.x ORDER BY d.x"
                   "SELECT DISTINCT d.x FROM (SELECT 1 AS x UNION ALL SELECT 1) d"
                   "SELECT a.x,b.y FROM (SELECT 1 AS x UNION ALL SELECT 2) a LEFT JOIN (SELECT 1 AS y) b ON a.x=b.y ORDER BY a.x"
                   "SELECT a.x,b.y FROM (SELECT 1 AS x) a RIGHT JOIN (SELECT 1 AS y UNION ALL SELECT 2) b ON a.x=b.y ORDER BY b.y"
                   "SELECT a.x,b.y FROM (SELECT 1 AS x UNION ALL SELECT 3) a FULL JOIN (SELECT 1 AS y UNION ALL SELECT 2) b ON a.x=b.y ORDER BY a.x,b.y"
                   "SELECT a.x,b.y FROM (SELECT 1 AS x WHERE false) a RIGHT JOIN (SELECT 2 AS y) b ON true"
                   "SELECT d.x,rank() OVER(ORDER BY d.x),sum(d.x) OVER(ORDER BY d.x) FROM (SELECT 2 AS x UNION ALL SELECT 1 UNION ALL SELECT 2) d ORDER BY d.x"
                   "SELECT d.x,sum(d.x) OVER(ORDER BY d.x ROWS UNBOUNDED PRECEDING) FROM (SELECT 1 AS x UNION ALL SELECT 2) d ORDER BY d.x LIMIT 1"
                   "SELECT d.x,count(*) OVER() FROM (SELECT 1 AS x UNION ALL SELECT 2) d ORDER BY d.x"
                   "SELECT (SELECT d.x+1) FROM (SELECT 1 AS x UNION ALL SELECT 2) d"))
      (rove:ok (equalp (subquery-test-rows sql)
                       (subquery-test-rows (format nil "WITH q AS MATERIALIZED (~a) SELECT * FROM q" sql)))
               sql)))

(rove:deftest cte-lexical-and-correlated-definitions
    (dolist (case
                '(("WITH a AS (SELECT 1 AS x),b AS (SELECT x FROM a) SELECT (WITH a AS (SELECT 2 AS x) SELECT x FROM b)" ((1)))
                  ("SELECT (WITH q AS MATERIALIZED(SELECT d.x AS x) SELECT a.x+b.x FROM q a CROSS JOIN q b) FROM (SELECT 1 AS x UNION ALL SELECT 2) d" ((2) (4)))
                  ("SELECT (WITH q AS (SELECT d.x AS x) SELECT (SELECT x FROM q)) FROM (SELECT 1 AS x UNION ALL SELECT 2) d" ((1) (2)))
                  ("WITH q AS (SELECT 1 AS x) SELECT x FROM q UNION ALL SELECT x+1 FROM q" ((1) (2)))))
      (rove:ok (equal (second case) (subquery-test-rows (first case))) (first case))))

(rove:deftest cte-correlated-state-lifetime-and-static-reference-plan
    (let* ((source (format nil "~{~a~^ UNION ALL ~}"
                           (loop for value from 1 to 30 collect (format nil "SELECT ~d AS x" value))))
           (plan (plan-select-query
                  (first (parse-statements
                          (format nil "SELECT (WITH q AS NOT MATERIALIZED(SELECT d.x AS x) SELECT x FROM q WHERE x>0) FROM (~a) d" source)))))
           (child (sql-subplan-plan (first (getf (query-plan-prepared plan) :sublinks))))
           (reference (first (query-plan-cte-reference-plans child)))
           (nodes (hash-table-count (query-plan-metadata reference)))
           (*query-plan-instrumentation-p* t)
           (counts nil))
      (dotimes (execution 2)
        (map-query-plan-rows plan (getf (query-plan-prepared plan) :relations)
                             (lambda (row)
                               (declare (ignore row))
                               (push (list (hash-table-count *cte-open-states*)
                                           (sql-iterator-registry-count *sql-open-iterators*)) counts))))
      (rove:ok (= 60 (length counts)))
      ;; The outer iterator and its active arm remain open while they deliver a row.
      ;; Correlated CTE state and iterators must not accumulate across rows.
      (rove:ok (every (lambda (entry)
                        (and (zerop (first entry))
                             (<= (second entry) (+ 1 (* 2 (hash-table-count (query-plan-metadata plan)))))))
                      counts))
      (rove:ok (= nodes (hash-table-count (query-plan-metadata reference))))
      (rove:ok (= 30 (plan-node-metadata-actual-loops
                      (gethash (query-plan-physical reference) (query-plan-metadata reference)))))
      (rove:ok (search "per reference" (format-query-plan plan nil t)))))

(rove:deftest query-root-closes-first-nested-cte-on-unwind
    (let* ((plan (plan-select-query
                  (first (parse-statements
                          "WITH q AS MATERIALIZED (SELECT 7 AS x) SELECT x FROM q"))))
           (definition (first (getf (query-plan-prepared plan) :ctes)))
           (producer nil))
      (catch 'stop
        (call-with-query-cte-execution
         t
         (lambda ()
           (rove:ok (eq :deferred *cte-open-states*))
           (call-with-query-cte-execution
            nil
            (lambda ()
              (setf producer (make-cte-producer-state definition nil nil nil))))
           (rove:ok (equal (list producer) (open-cte-execution-states)))
           (throw 'stop nil))))
      (rove:ok (cte-execution-state-closed-p producer))))

(rove:deftest query-owner-retains-shared-cte-until-close
    (let ((owner (make-query-execution-owner))
          (producer nil))
      (unwind-protect
           (progn
             (call-with-query-execution-owner
              owner
              (lambda ()
                (rove:ok (eq :deferred *cte-open-states*))
                (rove:ok (equal '((14))
                                (subquery-test-rows
                                 "WITH q AS MATERIALIZED (SELECT 7 AS x)
                                  SELECT a.x+b.x FROM q a CROSS JOIN q b")))
                (let ((states (open-cte-execution-states)))
                  (rove:ok (= 1 (length states)))
                  (setf producer (first states)))))
             (call-with-query-execution-owner
              owner
              (lambda ()
                (rove:ok (equal (list producer) (open-cte-execution-states)))
                (rove:ok (not (cte-execution-state-closed-p producer))))))
        (close-query-execution-owner owner))
      (rove:ok (cte-execution-state-closed-p producer))))

(rove:deftest cte-shared-producer-instrumentation
    (let* ((plan (plan-select-query
                  (first (parse-statements
                          "WITH q AS MATERIALIZED(SELECT 1 AS x UNION ALL SELECT 2) SELECT a.x,b.x FROM q a CROSS JOIN q b"))))
           (producer (sql-cte-plan (first (getf (query-plan-prepared plan) :ctes))))
           (*query-plan-instrumentation-p* t))
      (map-query-plan-rows plan (getf (query-plan-prepared plan) :relations)
                           (lambda (row) (declare (ignore row))))
      (rove:ok (= 1 (plan-node-metadata-actual-loops
                     (gethash (query-plan-physical producer) (query-plan-metadata producer)))))
      (rove:ok (= 2 (plan-node-metadata-actual-row-count
                     (gethash (query-plan-physical producer) (query-plan-metadata producer)))))
      (rove:ok (search "CTE q (shared)" (format-query-plan plan nil t)))))
