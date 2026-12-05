;;;; recursive-cte-tests.lisp -- recursive binding analysis and iterative results.
(in-package #:pg)

(rove:deftest recursive-cache-discovery-visits-executable-subquery-scopes
    (let* ((nearest (make-sql-cte :name "nearest"))
           (outer (make-sql-cte :name "outer"))
           (*recursive-cte-generation-caches* (list (cons nearest :nearest) (cons outer :outer)))
           (*recursive-cte-worktables* (list (cons nearest nil) (cons outer nil)))
           (nearest-ref (list :cte nearest :cte-worktable t))
           (outer-ref (list :cte outer :cte-worktable t))
           (hidden (list :subplan (make-sql-subplan :prepared (list :relations (list nearest-ref)))))
           (visible (list :subplan (make-sql-subplan :prepared (list :relations (list outer-ref)))))
           (call (list :func "f" (list (list :const hidden) visible) :saved hidden)))
      (rove:ok (eq :outer (prepared-query-worktable-cache (list :where call))))
      (rove:ok (eq :outer
                   (prepared-query-worktable-cache
                    (list :windows (list (list :partition (list visible) :saved hidden))))))
      (rove:ok (eq :nearest
                   (prepared-query-worktable-cache
                    (list :where (list :subplan
                                       (make-sql-subplan :test hidden
                                                         :prepared (list :relations (list outer-ref))))))))))

(rove:deftest recursive-cte-counting-and-union
    (dolist (case '(("WITH RECURSIVE r(n) AS(SELECT 1 UNION ALL SELECT n+1 FROM r WHERE n<4) SELECT n FROM r" ((1) (2) (3) (4)))
                    ("WITH RECURSIVE r(n) AS(SELECT 1 UNION SELECT n FROM r) SELECT n FROM r" ((1)))
                    ("WITH RECURSIVE a AS(SELECT n FROM b),b(n) AS(SELECT 7) SELECT n FROM a" ((7)))
                    ("WITH RECURSIVE r(s,n) AS(SELECT 'a',1 UNION ALL SELECT s||'b',n+1 FROM r WHERE n<3) SELECT s FROM r" (("a") ("ab") ("abb")))
                    ("WITH RECURSIVE r(n) AS(SELECT 1/0 UNION ALL SELECT n+1 FROM r) SELECT 7" ((7)))
                    ("WITH RECURSIVE r(n) AS(WITH r AS(SELECT 7 AS n) SELECT n FROM r) SELECT n FROM r" ((7)))
                    ("WITH RECURSIVE a AS(SELECT n FROM b),b AS(WITH a AS(SELECT 7 AS n) SELECT n FROM a) SELECT n FROM a" ((7)))
                    ("WITH RECURSIVE r(n) AS(SELECT 1 UNION ALL (WITH s AS(SELECT n+1 AS n FROM r WHERE n<3) SELECT n FROM s)) SELECT n FROM r" ((1) (2) (3)))
                    ("WITH RECURSIVE r(n) AS(SELECT 1 UNION ALL SELECT d.n+1 FROM (SELECT n FROM r) d WHERE d.n<3) SELECT n FROM r" ((1) (2) (3)))
                    ("WITH RECURSIVE r(n) AS(SELECT 1 UNION ALL SELECT n+1 FROM r WHERE n<100) SELECT n FROM r LIMIT 2" ((1) (2)))))
      (rove:ok (equalp (second case) (subquery-test-rows (first case))) (first case))))

(rove:deftest recursive-cte-single-row-values
    (dolist (case '(("WITH RECURSIVE r(n) AS(VALUES(0) UNION ALL SELECT n+1 FROM r WHERE n<3) SELECT n FROM r" ((0) (1) (2) (3)))
                    ("VALUES(1,'a')" ((1 "a")))
                    ("SELECT column1,column2 FROM (VALUES(1,2)) v" ((1 2)))
                    ("SELECT (VALUES(7))" ((7)))
                    ("SELECT ((VALUES(7)))" ((7)))
                    ("SELECT 7 IN (VALUES(7))" ((t)))
                    ("VALUES(1) UNION ALL VALUES(2)" ((1) (2)))
                    ("VALUES(1) ORDER BY column1+1" ((1)))
                    ("VALUES(1) ORDER BY (SELECT column1)" ((1)))
                    ("SELECT (VALUES(v.x) ORDER BY column1+1) FROM (SELECT 7 AS x) v" ((7)))))
      (rove:ok (equalp (second case) (subquery-test-rows (first case))) (first case)))
  (rove:ok (equal (list (list +null+)) (subquery-test-rows "VALUES(NULL)")))
  (dolist (case '(("VALUES(sum(1))" "42803")
                  ("VALUES(row_number() OVER())" "42P20")
                  ("VALUES(pg_get_publication_tables(VARIADIC ARRAY[]::text[]))" "0A000")
                  ("VALUES('1') UNION SELECT 1" "42804")))
    (let ((caught nil))
      (handler-case (subquery-test-rows (first case))
        (pg-error (error) (setf caught error)))
      (rove:ok (and caught (string= (pg-error-sqlstate caught) (second case)))
               (first case)))))

(rove:deftest multi-row-values-query-types-and-execution
    (rove:ok (equalp '((3) (2))
                     (subquery-test-rows "VALUES (1), (3), (2) ORDER BY column1 + 1 DESC LIMIT 2")))
  (rove:ok (equalp '((4) (8) (1))
                   (subquery-test-rows "WITH c(n) AS (VALUES (4), (8)) VALUES ((SELECT min(n) FROM c)), ((SELECT max(n) FROM c)), (1)")))
  (rove:ok (equalp (list (list +null+) (list +null+) (list 2147483648))
                   (subquery-test-rows "VALUES (NULL), (NULL), (2147483648::bigint)")))
  (rove:ok (equal "42601"
                  (handler-case (progn (parse-statements "VALUES (1),(1,2)") nil)
                    (pg-error (condition) (pg-error-sqlstate condition))))))

(rove:deftest values-ordering-evaluates-seed-once
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "postgres"))
           (database (make-database :name "postgres" :oid 1)))
      (setf (gethash "postgres" (catalog-databases *catalog*)) database)
      (setf (gethash "values_seed_once" (database-sequences database))
            (make-pg-sequence :name "values_seed_once" :oid 9904))
      (let ((original (symbol-function 'sequence-nextval))
            (calls 0))
        (unwind-protect
             (progn
               (setf (symbol-function 'sequence-nextval)
                     (lambda (name &optional expected-oid)
                       (declare (ignore expected-oid))
                       (assert (string= name "values_seed_once"))
                       (incf calls)))
               (rove:ok (equal '((1))
                               (subquery-test-rows
                                "VALUES(nextval('values_seed_once')) ORDER BY column1+1")))
               (rove:ok (= calls 1) "ORDER BY reads the projected VALUES column"))
          (setf (symbol-function 'sequence-nextval) original)))))

(rove:deftest greatest-rejects-call-modifiers
    (let ((caught nil))
      (handler-case (subquery-test-rows "SELECT \"greatest\"(1,2)")
        (pg-error (error) (setf caught error)))
      (rove:ok (and caught (string= (pg-error-sqlstate caught) "42883"))
               "Quoted greatest uses ordinary function lookup"))
  (dolist (sql '("SELECT greatest(ALL 1,2)"
                 "SELECT greatest(DISTINCT 1,2)"
                 "SELECT greatest(1,2 ORDER BY 1)"
                 "SELECT greatest(VARIADIC ARRAY[1,2])"
                 "SELECT greatest(a => 1)"
                 "SELECT greatest()"
                 "SELECT least(ALL 1,2)"
                 "SELECT least(DISTINCT 1,2)"
                 "SELECT least(1,2 ORDER BY 1)"
                 "SELECT least(VARIADIC ARRAY[1,2])"
                 "SELECT least(a => 1)"
                 "SELECT least()"))
    (let ((caught nil))
      (handler-case (subquery-test-rows sql)
        (pg-error (error) (setf caught error)))
      (rove:ok (and caught (string= (pg-error-sqlstate caught) "42601")) sql))))

(rove:deftest recursive-cte-analysis-rejections
    (dolist (case '(("WITH RECURSIVE r(n) AS(SELECT n FROM r) SELECT * FROM r" "42P19")
                    ("WITH RECURSIVE r(n) AS(SELECT n FROM r UNION ALL SELECT 1) SELECT * FROM r" "42P19")
                    ("WITH RECURSIVE r(n) AS(WITH s AS(SELECT n FROM r) SELECT 1 UNION ALL SELECT n+1 FROM r) SELECT * FROM r" "42P19")
                    ("WITH RECURSIVE r(n) AS(SELECT 1 UNION ALL SELECT r.n+1 FROM (SELECT 1 AS x) d LEFT JOIN r ON true) SELECT * FROM r" "42P19")
                    ("WITH RECURSIVE r(n) AS(SELECT 1 UNION ALL SELECT a.n FROM r a CROSS JOIN r b) SELECT * FROM r" "42P19")
                    ("WITH RECURSIVE r(n) AS(SELECT 1 UNION ALL SELECT n+1 FROM r WHERE EXISTS(SELECT 1 FROM r)) SELECT * FROM r" "42P19")
                    ("WITH RECURSIVE r(n) AS(SELECT 1 UNION ALL SELECT count(*) FROM r) SELECT * FROM r" "42P19")
                    ("WITH RECURSIVE r(n) AS(SELECT 1 UNION ALL SELECT n+1 FROM r ORDER BY 1) SELECT * FROM r" "0A000")
                    ("WITH RECURSIVE r(n) AS(SELECT 1 UNION ALL SELECT n+1 FROM r LIMIT 3) SELECT * FROM r" "0A000")
                    ("WITH RECURSIVE a AS(SELECT * FROM b),b AS(SELECT * FROM a) SELECT * FROM a" "0A000")
                    ("WITH RECURSIVE r(n) AS(SELECT 1 UNION ALL SELECT n::int8 FROM r) SELECT * FROM r" "42804")
                    ("WITH RECURSIVE r(n) AS(SELECT 'a' UNION ALL SELECT 1 FROM r) SELECT * FROM r" "22P02")
                    ("WITH RECURSIVE r(s) AS(SELECT 'a'::varchar(2) UNION ALL SELECT (s||'b')::varchar(3) FROM r) SELECT * FROM r" "42804")))
      (let ((caught nil))
        (handler-case (plan-select-query (first (parse-statements (first case))))
          (pg-error (error) (setf caught error)))
        (rove:ok (and caught (string= (second case) (pg-error-sqlstate caught))) (first case)))))

(rove:deftest recursive-cte-seed-type-resolution
    (dolist (operation '("UNION" "UNION ALL"))
      (dolist (case '(("SELECT 'a'" "SELECT 1 FROM r" "22P02")
                      ("SELECT 'bad'" "SELECT true FROM r" "22P02")
                      ("SELECT '1'" "SELECT 1 FROM r" "42804")
                      ("SELECT NULL" "SELECT 1 FROM r" "42804")
                      ("SELECT 'a'" "SELECT n::varchar FROM r" "42804")
                      ("SELECT 'a'" "SELECT n::varchar(2) FROM r" "42804")
                      ("SELECT 'a'::text" "SELECT 1 FROM r" "42804")
                      ("SELECT 1" "SELECT n::int8 FROM r" "42804")
                      ("SELECT 'a'::varchar(2)" "SELECT n::varchar(3) FROM r" "42804")))
        (let ((sql (format nil "WITH RECURSIVE r(n) AS(~a ~a ~a) SELECT * FROM r"
                           (first case) operation (second case)))
              (caught nil))
          (handler-case (plan-select-query (first (parse-statements sql)))
            (pg-error (error) (setf caught error)))
          (rove:ok (and caught (string= (pg-error-sqlstate caught) (third case))) sql))))
  (rove:ok (equal '(("a"))
                  (subquery-test-rows
                   "WITH RECURSIVE r(n) AS(SELECT 'a' UNION SELECT n::text FROM r) SELECT n FROM r"))
           "Unknown seeds expose text to the recursive arm without pre-coercing UNION input"))

(rove:deftest recursive-cte-generation-and-parameter-epochs
    (dolist (case
                '(("WITH RECURSIVE r(n) AS(SELECT 1 UNION ALL SELECT q.n FROM(SELECT 1 AS i UNION ALL SELECT 2) g CROSS JOIN LATERAL(WITH s AS MATERIALIZED(SELECT n+g.i AS n FROM r WHERE n<2) SELECT n FROM s) q) SELECT n FROM r"
                   ((1) (2) (3)))
                  ("WITH RECURSIVE r(n) AS(SELECT 1 UNION ALL(WITH s AS MATERIALIZED(SELECT n FROM r) SELECT n+1 FROM s WHERE n<4)) SELECT n FROM r"
                   ((1) (2) (3) (4)))
                  ("WITH RECURSIVE r(n) AS(SELECT 1 UNION ALL SELECT n+1 FROM r WHERE n<2) SELECT (WITH RECURSIVE r(n) AS(SELECT 7 UNION ALL SELECT n+1 FROM r WHERE n<8) SELECT sum(n) FROM r),n FROM r ORDER BY n"
                   ((15 1) (15 2)))))
      (rove:ok (equalp (subquery-test-rows (first case)) (second case)) (first case))))

(rove:deftest mandelbrot-function-volatility
    (dolist (name '("chr" "array_to_string" "string_to_array" "greatest" "least"))
      (rove:ok (not (analyzed-expression-volatile-p (list :func name nil))) name)
      (rove:ok (not (cte-volatile-call-p (list :func name nil))) name)
      (rove:ok (analyzed-expression-volatile-p
                (list :func name (list (list :func "random" nil)))) name)))

(rove:deftest recursive-cte-explain-and-rescan
    (let* ((plan (plan-select-query
                  (first (parse-statements
                          "WITH RECURSIVE t(n) AS(SELECT 1 UNION ALL SELECT n+1 FROM t WHERE n<4) SELECT n FROM t"))))
           (definition (first (getf (query-plan-prepared plan) :ctes)))
           (producer (sql-cte-plan definition))
           (nodes (collect-query-plan-nodes (query-plan-physical producer)))
           (recursive (find :recursive-union nodes :key #'first))
           (worktable (find :worktable-scan nodes :key #'first)))
      (rove:ok (and recursive worktable) "The producer exposes recursive and worktable operators")
      (rove:ok (search "Recursive Union" (format-query-plan plan)))
      (dotimes (run 2)
        (let ((*query-plan-instrumentation-p* t) (rows nil))
          (map-query-plan-rows plan (getf (query-plan-prepared plan) :relations)
                               (lambda (row) (push (coerce (car row) 'list) rows)))
          (rove:ok (equal (nreverse rows) '((1) (2) (3) (4))))
          (rove:ok (= 1 (plan-node-metadata-actual-loops
                         (gethash recursive (query-plan-metadata producer)))))
          (rove:ok (= 4 (plan-node-metadata-actual-loops
                         (gethash worktable (query-plan-metadata producer)))))))))
