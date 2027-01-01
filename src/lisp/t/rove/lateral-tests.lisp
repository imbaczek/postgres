;;;; lateral-tests.lisp -- lexical FROM parameters and per-left rescans.
(in-package #:pg)

(rove:deftest lateral-dependent-query-results
    (dolist (case
                '(("SELECT a.x,b.y FROM (SELECT 1 AS x UNION ALL SELECT 2) a CROSS JOIN LATERAL (SELECT a.x+1 AS y) b ORDER BY a.x" ((1 2) (2 3)))
                  ("SELECT a.x,b.y FROM (SELECT 1 AS x UNION ALL SELECT 2) a LEFT JOIN LATERAL (SELECT a.x AS y WHERE a.x=1) b ON true ORDER BY a.x" ((1 1) (2 :null)))
                  ("SELECT a.x,b.y,c.z FROM (SELECT 1 AS x UNION ALL SELECT 2) a CROSS JOIN LATERAL (SELECT a.x+1 AS y) b CROSS JOIN LATERAL (SELECT a.x+b.y AS z) c ORDER BY a.x" ((1 2 3) (2 3 5)))
                  ("SELECT a.x,b.y FROM (SELECT 1 AS x UNION ALL SELECT 2) a CROSS JOIN LATERAL (SELECT a.x AS y UNION ALL SELECT a.x+10) b ORDER BY a.x,b.y" ((1 1) (1 11) (2 2) (2 12)))
                  ("SELECT a.x,b.y FROM (SELECT 1 AS x UNION ALL SELECT 2) a CROSS JOIN LATERAL (WITH q AS MATERIALIZED (SELECT a.x AS y) SELECT q.y FROM q) b ORDER BY a.x" ((1 1) (2 2)))))
      (let ((expected (mapcar (lambda (row) (mapcar (lambda (value) (if (eq value :null) +null+ value)) row))
                              (second case))))
        (rove:ok (equalp expected (subquery-test-rows (first case))) (first case))
        (rove:ok (equalp expected
                         (subquery-test-rows
                          (format nil "WITH q AS MATERIALIZED (~a) SELECT * FROM q" (first case))))
                 "the demand-driven CTE executor uses the same lateral frames"))))

(rove:deftest lateral-derived-column-aliases
    (dolist (sql '("SELECT d.y FROM (SELECT 7 AS x) d(y)"
                   "SELECT d.y FROM (SELECT 7 AS x) a CROSS JOIN LATERAL (SELECT a.x) d(y)"))
      (rove:ok (equal '((7)) (subquery-test-rows sql)) sql))
  (rove:ok (equal '((7 8))
                  (subquery-test-rows "SELECT d.y,d.z FROM (SELECT 7 AS x,8 AS z) d(y)")))
  (rove:ok
   (signals-sqlstate-p "42P10" (prepare-select (first (parse-statements "SELECT * FROM (SELECT 7) d(x,y)"))))))

(rove:deftest lateral-function-ordinality-in-materialized-cte
    (rove:ok
     (equal '((2 22 2) (2 23 3) (4 42 2) (4 43 3))
            (subquery-test-rows
             "WITH q AS MATERIALIZED (
              SELECT l.factor, r.value, r.ordinality
              FROM unnest(ARRAY[2,4]) AS l(factor)
              CROSS JOIN LATERAL generate_series(l.factor*10+1,l.factor*10+3)
                  WITH ORDINALITY AS r(value)
              WHERE r.ordinality > 1
            ) SELECT * FROM q ORDER BY factor, ordinality"))))

(cl-spec:defproperty subscripts-use-the-arrays-actual-bounds
    ((start (range integer -8 8)) (count (range integer 1 11)) (direction (range integer 0 1)))
  (:about make-array-subscripts-iterator)
  (:trials (:normal 64))
  (let* ((indices (loop for i from start repeat count collect i))
         (sql (format nil "SELECT generate_subscripts('[~d:~d]={~{~d~^,~}}'::int[],1,~a)"
                      start (+ start count -1) indices (if (zerop direction) "false" "true"))))
    (equal (mapcar #'list (if (zerop direction) indices (reverse indices)))
           (subquery-test-rows sql))))

(rove:deftest subscripts-select-one-dimension-and-honor-strictness
    (unit-check-property 'subscripts-use-the-arrays-actual-bounds :seed 3632)
  (rove:ok (equal '((1 1) (2 2) (3 3))
                  (subquery-test-rows
                   "SELECT * FROM generate_subscripts('{{4,5,6},{7,8,9}}'::int[], 2) WITH ORDINALITY")))
  (dolist (args '("NULL::int[],1" "ARRAY[1],NULL" "ARRAY[1],1,NULL" "'{}'::int[],1"
                  "ARRAY[1,2],0" "ARRAY[1,2],2"))
    (rove:ok (null (subquery-test-rows (format nil "SELECT generate_subscripts(~a)" args))) args)))

(cl-spec:defproperty from-unnest-zips-to-the-longest-input
    ((left (range integer 0 12)) (right (range integer 0 12)))
  (:about analyze-from-function-target)
  (:trials (:normal 64))
  (let* ((sql (format nil "SELECT * FROM unnest('{~{~d~^,~}}'::int[], '{~{~d~^,~}}'::bigint[]) WITH ORDINALITY AS u(a,b,n)"
                      (loop for i from 1 to left collect i)
                      (loop for i from 1 to right collect (- i))))
         (expected (loop for i from 1 to (max left right)
                         collect (list (if (<= i left) i +null+) (if (<= i right) (- i) +null+) i))))
    (equal expected (subquery-test-rows sql))))

(rove:deftest from-unnest-preserves-positions-and-resets-for-each-outer-row
    (unit-check-property 'from-unnest-zips-to-the-longest-input :seed 3630)
  (rove:ok (equal (list (list 2 2 12 1) (list 2 +null+ 22 2)
                        (list 3 3 13 1) (list 3 +null+ 23 2))
                  (subquery-test-rows
                   "WITH q AS MATERIALIZED (
                        SELECT i, v, w, ordinality FROM generate_series(2,3) g(i)
                        CROSS JOIN unnest(ARRAY[i], ARRAY[i+10,i+20]) WITH ORDINALITY AS u(v,w)
                      ) SELECT * FROM q ORDER BY i, ordinality")))
  (rove:ok (equal (list (list +null+ "x" +null+) (list +null+ +null+ 2))
                  (subquery-test-rows
                   "SELECT * FROM unnest(NULL::int[], ARRAY['x'], ARRAY[NULL,2]) AS u(x,y,z)")))
  (dolist (case '(("SELECT * FROM pg_catalog.unnest(ARRAY[1],ARRAY[2])" "42883")
                  ("SELECT unnest(ARRAY[1],ARRAY[2])" "42883")
                  ("SELECT * FROM unnest(DISTINCT ARRAY[1],ARRAY[2])" "42883")
                  ("SELECT * FROM unnest(ARRAY[1],ARRAY[2]) AS u(a int,b int)" "42601")
                  ("SELECT * FROM unnest(ARRAY[1],NULL)" "42725")
                  ("SELECT * FROM unnest(ARRAY[1],ARRAY[2]) AS u(a,b,c)" "42P10")
                  ("SELECT unnest FROM unnest(ARRAY[1],ARRAY[2])" "42702")))
    (rove:ok (signals-sqlstate-p (second case) (prepare-select (first (parse-statements (first case)))))
             (first case))))

(rove:deftest lateral-scope-and-join-restrictions
    (dolist (case
                '(("SELECT * FROM pg_get_publication_tables(sum(1)::text)" "42803")
                  ("SELECT * FROM pg_get_publication_tables((row_number() OVER())::text)" "42P20")
                  ("SELECT b.y FROM (SELECT 1 AS x) a RIGHT JOIN LATERAL (WITH q AS (SELECT a.x) SELECT 1 AS y) b ON true" "42P10")
                  ("SELECT b.y FROM (SELECT 1 AS x) a CROSS JOIN (SELECT a.x AS y) b" "42P01")
                  ("SELECT b.y FROM (SELECT 1 AS x) a RIGHT JOIN LATERAL (SELECT a.x AS y) b ON true" "42P10")
                  ("SELECT b.y FROM (SELECT 1 AS x) a FULL JOIN LATERAL (SELECT a.x AS y) b ON true" "42P10")
                  ("SELECT b.y FROM LATERAL (SELECT a.x AS y) b CROSS JOIN (SELECT 1 AS x) a" "42P01")))
      (rove:ok (signals-sqlstate-p (second case) (prepare-select (first (parse-statements (first case)))))
               (first case)))
  (rove:ok (equal '((2)) (subquery-test-rows
                          "SELECT b.y FROM (SELECT 1 AS x) a RIGHT JOIN LATERAL (SELECT 2 AS y) b ON true")))
  (rove:ok (equal '((7)) (subquery-test-rows
                          "SELECT (SELECT b.y FROM (SELECT 1 AS x) a CROSS JOIN (SELECT d.x AS y) b) FROM (SELECT 7 AS x) d"))))

(rove:deftest lateral-pull-iterator-closes-each-parameter-epoch
    (let ((opens nil) (closes nil) (next 0))
      (let* ((left (make-sql-iterator
                    (lambda ()
                      (when (< next 3) (values (vector (incf next)) t nil nil #(51))))))
             (iterator
               (make-lateral-join-iterator
                '(:type :left :qual (:bool t) :left-width 1 :right-width 1)
                left
                (lambda (row origins presence)
                  (declare (ignore origins))
                  (rove:ok (equalp presence #(51)))
                  (let ((value (aref row 0)) (done nil))
                    (push value opens)
                    (make-sql-iterator
                     (lambda () (unless done (setf done t) (values (vector value) t nil nil #(52))))
                     (lambda () (push value closes))))))))
        (unwind-protect
             (progn
               (rove:ok (equalp #((1 1) (2 2))
                                (coerce (loop repeat 2 collect
                                                       (coerce (sql-iterator-next iterator) 'list)) 'vector)))
               (rove:ok (equal '(2 1) opens))
               (rove:ok (equal '(1) closes)))
          (close-sql-iterator iterator))
        (rove:ok (equal '(2 1) closes) "early stop closes the current right invocation"))))

(rove:deftest subquery-scan-releases-frame-when-child-opening-fails
    (let* ((close-cache (symbol-function 'close-cte-frame-cache))
           (closed nil)
           (parent-frames (list (make-subquery-parameter-frame #(1))))
           (*subquery-outer-frames* parent-frames))
      (unwind-protect
           (progn
             (setf (symbol-function 'close-cte-frame-cache)
                   (lambda (cache)
                     (push cache closed)
                     (funcall close-cache cache)))
             (rove:ok
              (signals-sqlstate-p "0A000" (make-subquery-scan-iterator
                                           '(:subquery-scan 0 42 (:unsupported))
                                           (list (list :table (make-pg-class :oid 42))))))
             (rove:ok (and (= 1 (length closed)) (hash-table-p (first closed))))
             (rove:ok (eq parent-frames *subquery-outer-frames*)))
        (setf (symbol-function 'close-cte-frame-cache) close-cache))))
