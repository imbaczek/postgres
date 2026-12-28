(in-package #:pg)

(cl-spec:defproperty simple-query-syntax-matches-fresh-parse
    ((key (range integer 0 9999999999)) (delta (range integer 0 999)))
  (:about parse-simple-message parse-statements)
  (:trials (:normal 100))
  (let* ((*simple-query-parses* (make-array 1 :initial-element nil))
         (pattern "BEGIN; SELECT k FROM t WHERE k=~10,'0d; UPDATE t SET v=v+~3,'0d WHERE k=~10,'0d; COMMIT")
         (initial (parse-simple-message (format nil pattern 1 1 1)))
         (template (svref *simple-query-parses* 0))
         (sql (format nil pattern key delta (- 9999999999 key))))
    ;; Mutating a returned tree must never poison the next execution.
    (setf (getf (second initial) :where) nil)
    (let ((next (parse-simple-message sql)))
      (and template (eq template (svref *simple-query-parses* 0))
           (equal next (parse-statements sql :collect-activity-text-p t))
           (not (eq (getf (third initial) :sets) (getf (third next) :sets)))))))

(rove:deftest simple-query-syntax-boundaries
    (unit-check-property 'simple-query-syntax-matches-fresh-parse)
  (let ((*simple-query-parses* (make-array 1 :initial-element nil)))
    (flet ((parsed (parse)
             (handler-case (funcall parse)
               (pg-error (condition) (pg-error-sqlstate condition)))))
      (dolist (sql '("SELECT 123" "SELECT 12x" "SELECT 1.2" "SELECT 1e2" "SELECT 0xA"
                     "SELECT 1_2" "SELECT 9999" "SELECT 001" "SELECT 1;2" "SELECT 1+2"
                     "SELECT -11, 12" "SELECT -22, 23" "SELECT -22, 24"
                     "SELECT 1 /* 2 */; SELECT 3" "SELECT 9 /* 2 */; SELECT 4"
                     "SELECT 1 ORDER BY 1" "SELECT 1 ORDER BY 2"))
        (rove:ok (equal (parsed (lambda () (parse-simple-message sql)))
                        (parsed (lambda () (parse-statements sql :collect-activity-text-p t))))
                 sql))))
  (dolist (sql '("SELECT '123'" "SELECT 1::integer" "SELECT $1 + 1" "SELECT abs(1)"
                 "SELECT 0x1" "SELECT 1_2" "SELECT -1"))
    (let ((*simple-query-parses* (make-array 1 :initial-element nil)))
      (parse-simple-message sql)
      (rove:ok (null (svref *simple-query-parses* 0)) sql))))

(cl-spec:defproperty partial-index-batch-preserves-row-order
    ((size (range integer 1 64)) (mask (range integer 0 65535)))
  (:about compact-partial-index-batch)
  (:trials (:normal 100))
  (let* ((keys (make-array (* 3 size) :initial-element :other-index))
         (leaves (make-array size))
         (route (make-btree-insert-route :checked-leaves leaves))
         (tids (loop for i below size collect (cons 42 (1+ i))))
         (expected
           (loop for i below size
                 for keep = (logbitp (mod i 16) mask)
                 do (setf (svref keys (1+ (* 3 i))) (and keep i)
                          (svref leaves i) (+ 100 i))
                 when keep collect i))
         (selected (compact-partial-index-batch route keys 1 3 tids)))
    (and (equal expected (mapcar (lambda (tid) (1- (cdr tid))) selected))
         (loop for i in expected for offset from 0
               always (and (= i (svref keys (1+ (* 3 offset))))
                           (= (+ i 100) (svref leaves offset))))
         (loop for i below size
               always (and (eq :other-index (svref keys (* 3 i)))
                           (eq :other-index (svref keys (+ 2 (* 3 i)))))))))

(rove:deftest partial-index-batch-keeps-probe-hints-aligned
    (unit-check-property 'partial-index-batch-preserves-row-order)
  (let ((route (make-btree-insert-route))
        (tids '((4 . 1) (4 . 2) (4 . 3))))
    (rove:ok (null (compact-partial-index-batch route (vector nil nil nil) 0 1 tids)))
    (rove:ok (equal '((4 . 2)) (compact-partial-index-batch route (vector nil #(1) nil) 0 1 tids)))))

(cl-spec:defproperty values-literals-match-expression-parser
    ((magnitude (range integer 0 4294967296)) (scale (range integer 0 999)))
  (:about parse-values-item parse-unary)
  (:trials (:normal 100))
  (loop for spelling in (list (format nil "~d" magnitude)
                              (format nil "'~d''s'" magnitude)
                              (format nil "-~d" magnitude)
                              (format nil "+~d.~d" magnitude scale)
                              (format nil "-~d.~de-2" magnitude scale))
        always (loop for delimiter in '("," ")")
                     for tokens = (tokenize (concatenate 'string spelling delimiter))
                     for item = (make-sql-parser :tokens tokens)
                     for expr = (make-sql-parser :tokens tokens)
                     always (and (equal (parse-values-item item) (parse-expr expr))
                                 (eq (pcur item) (pcur expr))
                                 (string= (pval item) delimiter)))))

(rove:deftest values-item-keeps-unary-precedence
    (unit-check-property 'values-literals-match-expression-parser)
  (let* ((fields (list nil))
         (parser (make-sql-parser :tokens (tokenize "('λ', 42, 42)") :source-fields fields))
         (row (parse-values-row parser)))
    (rove:ok (equal (mapcar #'cdr (car fields)) '(10 6)))
    (rove:ok (eq (caar (car fields)) (third row)))
    (rove:ok (eq (caadr (car fields)) (second row))))
  (let ((sql "INSERT INTO t VALUES (-2147483648,-9223372036854775808,+42,-1::int,-1.23e4)"))
    (rove:ok (equal (getf (first (parse-statements sql)) :rows)
                    '(((:const -2147483648) (:const -9223372036854775808)
                       (:unary "+" (:const 42)) (:unary "-" (:cast (:const 1) :int4 -1))
                       (:numeric-literal "-1.23e4"))))))
  (dolist (spelling '("-2147483648" "-9223372036854775808" "- /* comment */ 0.000"
                      "-1::int" "-2 + 3" "+2 ^ 3" "- -1" "-$1" "-(1+2)"
                      "TRUE" "false" "NULL" "default" "\"true\"" "null::int"))
    (let* ((tokens (tokenize (concatenate 'string spelling ")")))
           (item (make-sql-parser :tokens tokens))
           (expr (make-sql-parser :tokens tokens)))
      (rove:ok (equal (parse-values-item item) (parse-expr expr)) spelling)
      (rove:ok (and (eq (pcur item) (pcur expr)) (punct-p item #\))) spelling))))

(rove:deftest insert-select-parser
    (dolist (sql '("INSERT INTO dst SELECT 1"
                   "INSERT INTO dst(id) SELECT 1 UNION ALL SELECT 2 RETURNING id"
                   "INSERT INTO dst AS d SELECT 1 WHERE true RETURNING d.*"
                   "INSERT INTO dst WITH q AS(SELECT 1) SELECT * FROM q"
                   "INSERT INTO dst DEFAULT VALUES RETURNING *"))
      (rove:ok (eq :insert (getf (first (parse-statements sql)) :type)) sql)))

(cl-spec:defproperty disposable-values-match-reusable-analysis
    ((magnitude (range integer 0 10000000000)) (width (range integer 1 32)))
  (:about analyze-insert-values-rows)
  (:trials (:normal 64))
  (let* ((raw (list (list (list :const magnitude) (list :const "λ") (list :const "123"))
                    (list (list :const (- magnitude)) (list :const +null+) (list :const "456"))))
         (columns (vector (make-pg-column :attnum 1 :type :int8 :typmod -1)
                          (make-pg-column :attnum 2 :type :varchar :typmod (+ 4 width))
                          (make-pg-column :attnum 3 :type :int4 :typmod -1)))
         (scope (make-select-scope))
         (expected (analyze-insert-values-rows raw '(1 2 3) columns scope))
         (first-input (caar raw))
         (*disposable-insert-rows* raw)
         (actual (analyze-insert-values-rows raw '(1 2 3) columns scope)))
    (and (eq actual raw)
         (eq (caar actual) first-input)
         (loop for a in actual for b in expected
               always (loop for constant in a for assignment in b
                            always (and (eq (first constant) :const)
                                        (equal (cddr constant) (cddr assignment))
                                        (equal (eval-expr constant nil)
                                               (eval-subquery-assignment assignment nil))))))))

(rove:deftest disposable-insert-rows-require-a-private-parse
    (unit-check-property 'disposable-values-match-reusable-analysis)
  (let* ((*simple-query-parses* (make-array 16 :initial-element nil))
         (*simple-query-token-buffer* nil)
         (short "INSERT INTO dst VALUES (1,'a'),(DEFAULT,'b'),(3,'c'::text)")
         (sql (concatenate 'string short (make-string 300 :initial-element #\Space)))
         (columns (vector (make-pg-column :attnum 1 :type :int8 :typmod -1)
                          (make-pg-column :attnum 2 :type :varchar :typmod 9)))
         (scope (make-select-scope)))
    (rove:ok (null (nth-value 1 (parse-simple-message short))))
    (rove:ok (null (nth-value 1 (parse-simple-message (concatenate 'string sql "; SELECT 1")))))
    (multiple-value-bind (statements *disposable-insert-rows*) (parse-simple-message sql)
      (let* ((raw (getf (first statements) :rows))
             (other (copy-tree raw))
             (expected (analyze-insert-values-rows other '(1 2) columns scope)))
        (rove:ok (and (eq raw *disposable-insert-rows*) (equal other raw)))
        (let ((rows (analyze-insert-values-rows raw '(1 2) columns scope)))
          (rove:ok (equal (mapcar #'second (first rows)) '(1 "a")))
          (rove:ok (equal (rest rows) (rest expected))))
        (rove:ok (equal (analyze-insert-values-rows other '(1 2) columns scope) expected))))))

(rove:deftest disposable-insert-keeps-execution-errors
    (let* ((columns (vector (make-pg-column :attnum 1 :type :int2 :typmod -1)
                            (make-pg-column :attnum 2 :type :varchar :typmod 6)))
           (*disposable-insert-rows*
             (getf (first (parse-statements "INSERT INTO dst VALUES (32767,'ab'),(32768,'abc'),(-32769,'ab ')")) :rows))
           (rows (analyze-insert-values-rows *disposable-insert-rows* '(1 2) columns (make-select-scope))))
      (rove:ok (equal (mapcar #'first (first rows)) '(:const :const)))
      (flet ((state (assignment)
               (handler-case (eval-subquery-assignment assignment nil)
                 (pg-error (e) (pg-error-sqlstate e)))))
        (rove:ok (equal (mapcar #'state (second rows)) '("22003" "22001")))
        (rove:ok (equal (mapcar #'state (third rows)) '("22003" "ab"))))))

(rove:deftest values-unknown-inputs-use-destination-type
    (let* ((scope (make-select-scope))
           (column (make-pg-column :attnum 1 :type :int8 :typmod -1))
           (raw (getf (first (parse-statements "INSERT INTO dst VALUES ('4294967296'), (NULL)")) :rows))
           (rows (analyze-insert-values-rows raw '(1) (vector column) scope)))
      (loop for (input) in raw
            for (assignment) in rows
            for value in (list 4294967296 +null+)
            do (rove:ok (equal (second assignment) (list :const value :type :int8 :typmod -1)))
               (rove:ok (equal assignment (analyze-subquery-assignment (analyze-expr input scope) column))))))

(rove:deftest values-integer-inputs-retain-literal-types
    (let* ((scope (make-select-scope))
           (columns (vector (make-pg-column :attnum 1 :type :numeric :typmod -1)))
           (raw (loop for bound in (list +int4-min+ +int4-max+ +int8-min+ +int8-max+)
                      append (loop for n from (1- bound) to (1+ bound)
                                   collect (list (list :const n)))))
           (rows (analyze-insert-values-rows raw '(1) columns scope)))
      (loop for (input) in raw
            for (assignment) in rows
            do (rove:ok (equal (second assignment) (analyze-expr input scope)))
               (rove:ok (eq :numeric (expr-type assignment))))))

(rove:deftest values-analysis-preserves-column-and-parameter-order
    (let* ((columns (vector (make-pg-column :attnum 1 :type :int8 :typmod -1)
                            (make-pg-column :attnum 2 :type :varchar :typmod 9)))
           (*query-parameter-types* (vector nil nil))
           (scope (make-select-scope))
           (raw (getf (first (parse-statements "INSERT INTO dst VALUES ($1,7),(DEFAULT,$2),('abc',9)")) :rows))
           (original (copy-tree raw)))
      (let ((rows (analyze-insert-values-rows raw '(2 1) columns scope)))
        (rove:ok (equal original raw))
        (rove:ok (equalp #(:varchar :int8) *query-parameter-types*))
        (rove:ok (eq :default (first (second rows))))
        (let ((seen nil))
          (visit-prepared-query-local-expressions
           (lambda (expr) (when expr (push expr seen))) (list :dml-type :insert :rows rows))
          (rove:ok (equal (nreverse seen) (apply #'append rows))))
        (rove:ok (equal '((:varchar 9) (:int8 -1) (:default) (:int8 -1) (:varchar 9) (:int8 -1))
                        (loop for row in rows append
                                              (loop for expr in row
                                                    collect (if (eq expr :default) '(:default)
                                                                (list (expr-type expr) (getf (cddr expr) :typmod))))))))
      (let ((columns (vector (aref columns 0) (make-pg-column :attnum 2 :type :int4 :typmod -1))))
        (flet ((analyze (sql)
                 (let ((*query-parameter-types* (vector nil)))
                   (analyze-insert-values-rows (getf (first (parse-statements sql)) :rows)
                                               '(1 2) columns scope)
                   (aref *query-parameter-types* 0))))
          (rove:ok (eq :int4 (analyze "INSERT INTO dst VALUES ($1::int,$1),($1,DEFAULT)")))
          (rove:ok (signals-sqlstate-p "42P08" (analyze "INSERT INTO dst VALUES ($1,$1::int),($1,DEFAULT)")))))))

(rove:deftest insert-value-walks-use-executable-locations
    (let* ((column (make-pg-column :attnum 1 :type :int4))
           (input (cons column (list :const 1 :type :int4)))
           (row (list (list :const 2 :type :int4)))
           (target (list :expr (list :const 3 :type :int4)))
           (prepared (list :dml-type :insert :indirect-input-rows (list (vector input))
                           :rows (list row) :targets (list target)))
           (seen nil))
      (visit-prepared-query-local-expressions
       (lambda (expr) (when expr (push (second expr) seen))) prepared)
      (rove:ok (equal (nreverse seen) '(1 2 3)))
      (map-prepared-query-expressions
       (lambda (expr depth)
         (declare (ignore depth))
         (list :const (+ 10 (second expr)) :type :int4))
       prepared)
      (rove:ok (equal (mapcar #'second (list (cdr input) (car row) (getf target :expr)))
                      '(11 12 13)))
      (rove:ok (eq column (car input)))))

(rove:deftest insert-select-analysis
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "postgres"))
           (database (make-database :name "postgres" :oid 1))
           (table (make-pg-class :oid 9001 :name "dst" :relfilenode 9001
                                 :columns (vector (make-pg-column :name "id" :type :int4 :typmod -1 :attnum 1)
                                                  (make-pg-column :name "label" :type :varchar :typmod 9 :attnum 2)))))
      (setf (gethash "postgres" (catalog-databases *catalog*)) database
            (gethash "dst" (database-tables database)) table)
      (dolist (sql '("INSERT INTO dst SELECT '7'"
                     "INSERT INTO dst SELECT 7,'abc'"
                     "INSERT INTO dst SELECT 7 RETURNING old.id,new.id"))
        (let ((prepared (prepare-dml-subqueries (first (parse-statements sql)))))
          (rove:ok (getf prepared :insert-source-plan) sql)
          (rove:ok (null (select-scope-analysis-frame (getf prepared :scope))))))
      (dolist (sql '("INSERT INTO dst(id) SELECT 1,2"
                     "INSERT INTO dst(id,label) SELECT 1"))
        (let ((state nil))
          (handler-case (prepare-dml-subqueries (first (parse-statements sql)))
            (pg-error (error) (setf state (pg-error-sqlstate error))))
          (rove:ok (equal state "42601") sql)))))

(rove:deftest inline-insert-select-plan-recognizes-safe-generated-rows
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "postgres"))
           (database (make-database :name "postgres" :oid 1))
           (table (make-pg-class
                   :oid 9001 :name "dst" :relfilenode 9001
                   :columns (vector (make-pg-column :name "id" :type :int4 :typmod -1 :attnum 1)))))
      (setf (gethash "postgres" (catalog-databases *catalog*)) database
            (gethash "dst" (database-tables database)) table)
      (dolist (case '(("INSERT INTO dst SELECT generate_series(1, 100)" t)
                      ("INSERT INTO dst SELECT id FROM generate_series(1, 100) AS input(id)" t)
                      ("INSERT INTO dst SELECT (id::bigint * 671) % 103 FROM generate_series(1, 100) AS input(id)" t)
                      ("INSERT INTO dst SELECT (date '2026-01-01' + id) - date '2026-02-01' FROM generate_series(1, 100) AS input(id)" t)
                      ("INSERT INTO dst SELECT 1 + random()::int FROM generate_series(1, 100) AS input(id)" nil)
                      ("INSERT INTO dst SELECT CASE WHEN id % 2 = 0 THEN id ELSE 1 END FROM generate_series(1, 100) AS input(id)" t)
                      ("INSERT INTO dst SELECT CASE WHEN id % 0 = 0 THEN id ELSE 1 END FROM generate_series(1, 100) AS input(id)" nil)
                      ("INSERT INTO dst SELECT CASE WHEN id % 2 = 0 THEN random()::integer ELSE 1 END FROM generate_series(1, 100) AS input(id)" nil)
                      ("INSERT INTO dst SELECT random()::integer FROM generate_series(1, 100)" nil)
                      ("INSERT INTO dst SELECT id FROM dst" nil)))
        (destructuring-bind (sql expected) case
          (let* ((prepared (prepare-dml-subqueries (first (parse-statements sql))))
                 (source (getf prepared :insert-source-plan)))
            (rove:ok (eq expected (not (null (inline-insert-select-plan-p (query-plan-physical source)))))
                     sql))))))

(rove:deftest heap-insert-batches-require-independent-projections
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "postgres"))
           (database (make-database :name "postgres" :oid 1))
           (columns (vector (make-pg-column :name "id" :type :int4 :typmod -1 :attnum 1)))
           (dst (make-pg-class :oid 9001 :name "dst" :relfilenode 9001 :columns columns))
           (src (make-pg-class :oid 9002 :name "src" :relfilenode 9002 :columns columns)))
      (setf (gethash "postgres" (catalog-databases *catalog*)) database
            (gethash "dst" (database-tables database)) dst
            (gethash "src" (database-tables database)) src)
      (flet ((eligible (sql)
               (let* ((dml (prepare-dml-subqueries (first (parse-statements sql))))
                      (plan (getf dml :insert-source-plan))
                      (*subquery-registered-relations* (getf (query-plan-prepared plan) :relations)))
                 (inline-heap-insert-select-source-p plan dst))))
        (rove:ok (eligible "INSERT INTO dst SELECT id FROM src"))
        (rove:ok (eligible "INSERT INTO dst SELECT (id + 1)::int4 FROM src"))
        (rove:ng (eligible "INSERT INTO dst SELECT id + 1 FROM dst"))
        (rove:ng (eligible "INSERT INTO dst SELECT random()::int4 FROM src"))
        (rove:ng (eligible "INSERT INTO dst SELECT id FROM src WHERE id > 2")))))

(rove:deftest inline-insert-select-batches-generated-text
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "postgres"))
           (database (make-database :name "postgres" :oid 1))
           (columns (vector (make-pg-column :name "id" :type :int8 :typmod -1 :attnum 1)
                            (make-pg-column :name "payload" :type :varchar :typmod 131 :attnum 2)))
           (table (make-pg-class :oid 9001 :name "dst" :relfilenode 9001 :columns columns))
           (publish (symbol-function 'publish-indexed-insert-batch))
           (sizes nil)
           (stored nil))
      (setf (gethash "postgres" (catalog-databases *catalog*)) database
            (gethash "dst" (database-tables database)) table)
      (flet ((prepare (sql)
               (prepare-dml-subqueries (first (parse-statements sql)))))
        (let* ((prepared
                 (prepare "INSERT INTO dst SELECT id,
                         (CASE WHEN id % 2 = 0 THEN 'café' ELSE '世界' END) || id::text
                         FROM generate_series('-1'::bigint,128::bigint) AS input(id)"))
               (source (getf prepared :insert-source-plan))
               (volatile (prepare "INSERT INTO dst SELECT id, 'x' || length(random()::text)::text
                                 FROM generate_series(1::bigint,2::bigint) AS input(id)")))
          (rove:ok (inline-insert-select-plan-p (query-plan-physical source)))
          (rove:ok (not (inline-insert-select-plan-p
                         (query-plan-physical (getf volatile :insert-source-plan)))))
          (unwind-protect
               (progn
                 (setf (symbol-function 'publish-indexed-insert-batch)
                       (lambda (target relation xid indexes batch &key branch-scratch inline-toast-p)
                         (declare (ignore target relation xid indexes branch-scratch inline-toast-p))
                         (push (length batch) sizes)
                         (dolist (entry batch)
                           (push (coerce (deform-heap-tuple (second entry) columns) 'list) stored))
                         t))
                 (let ((*subquery-registered-relations* (getf (query-plan-prepared source) :relations)))
                   (rove:ok (= 130 (insert-inline-row-batches source prepared table 9001 1 '(:index)))))
                 (rove:ok (equal (nreverse sizes) '(64 64 2)))
                 (rove:ok (equal (nreverse stored)
                                 (loop for i from -1 to 128
                                       collect (list i (format nil "~A~D"
                                                               (if (evenp i) "café" "世界")
                                                               i))))))
            (setf (symbol-function 'publish-indexed-insert-batch) publish))))))

(rove:deftest inline-insert-select-flushes-bounded-batches-before-scalar-fallback
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "postgres"))
           (database (make-database :name "postgres" :oid 1))
           (columns (vector (make-pg-column :name "id" :type :int4 :typmod -1 :attnum 1)))
           (table (make-pg-class :oid 9001 :name "dst" :relfilenode 9001 :columns columns))
           (original-publish (symbol-function 'publish-inline-heap-insert-batch))
           (original-insert (symbol-function 'insert-tuple-with-unique))
           (batch-sizes nil)
           (first-tuple nil)
           (first-scratch nil)
           (writes nil))
      (setf (gethash "postgres" (catalog-databases *catalog*)) database
            (gethash "dst" (database-tables database)) table)
      (let* ((ast (first (parse-statements "INSERT INTO dst SELECT generate_series(1,150)")))
             (prepared (prepare-dml-subqueries ast))
             (source (getf prepared :insert-source-plan)))
        (unwind-protect
             (progn
               (setf (symbol-function 'publish-inline-heap-insert-batch)
                     (lambda (target relation xid tuples &key (return-tids-p t) compaction-scratch-cell)
                       (declare (ignore target relation xid))
                       (rove:ok (null *datum-origin-capture*))
                       (rove:ok (not return-tids-p))
                       (let ((first-batch-p (null batch-sizes)))
                         (push (length tuples) batch-sizes)
                         ;; Reject the second batch before publishing any of it.
                         (if first-batch-p
                             (progn
                               (rove:ok (equal compaction-scratch-cell '(nil)))
                               (setf first-tuple (first tuples)
                                     first-scratch compaction-scratch-cell)
                               (dolist (tuple tuples)
                                 (push (aref (deform-heap-tuple tuple columns :metadata :none) 0) writes))
                               t)
                             (progn
                               (rove:ok (eq first-tuple (first tuples)))
                               (rove:ok (eq first-scratch compaction-scratch-cell))
                               nil)))))
               (setf (symbol-function 'insert-tuple-with-unique)
                     (lambda (target values &rest keys)
                       (declare (ignore target keys))
                       (push (aref values 0) writes)))
               (rove:ok (= 150 (insert-inline-row-batches source prepared table 9001 1)))
               (rove:ok (equal batch-sizes '(64 64)))
               (rove:ok (equal (nreverse writes) (loop for i from 1 to 150 collect i))))
          (setf (symbol-function 'publish-inline-heap-insert-batch) original-publish
                (symbol-function 'insert-tuple-with-unique) original-insert)))))

(rove:deftest indexed-insert-select-preserves-prefix-error-order
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "postgres"))
           (database (make-database :name "postgres" :oid 1))
           (columns (vector (make-pg-column :name "id" :type :int4 :typmod -1 :attnum 1)))
           (table (make-pg-class :oid 9001 :name "dst" :relfilenode 9001 :columns columns))
           (publish (symbol-function 'publish-indexed-insert-batch))
           (insert (symbol-function 'insert-tuple-with-unique))
           (writes nil))
      (setf (gethash "postgres" (catalog-databases *catalog*)) database
            (gethash "dst" (database-tables database)) table)
      (flet ((insert-state (sql)
               (let* ((prepared (prepare-dml-subqueries (first (parse-statements sql))))
                      (source (getf prepared :insert-source-plan))
                      (*subquery-registered-relations* (getf (query-plan-prepared source) :relations)))
                 (handler-case
                     (insert-inline-row-batches source prepared table 9001 1 '(:index))
                   (pg-error (condition) (pg-error-sqlstate condition))))))
        (unwind-protect
             (progn
               (setf (symbol-function 'insert-tuple-with-unique)
                     (lambda (target values &rest keys)
                       (declare (ignore target keys))
                       (push (aref values 0) writes)
                       (ereport "23505" "fixture duplicate")))
               (rove:ok (equal "23505"
                               (insert-state "INSERT INTO dst SELECT generate_series(32767,32768)::smallint")))
               (rove:ok (equal writes '(32767)))
               ;; The conflict in row one precedes the zero divisor in row two.
               (setf writes nil)
               (rove:ok (equal "23505"
                               (insert-state "INSERT INTO dst SELECT 17 / (2-i) FROM generate_series(1,2) s(i)")))
               (rove:ok (equal writes '(17)))
               (setf writes nil
                     (symbol-function 'publish-indexed-insert-batch)
                     (lambda (target relation xid indexes prepared &key branch-scratch inline-toast-p)
                       (declare (ignore target relation xid indexes branch-scratch inline-toast-p))
                       (push (length prepared) writes)
                       (ereport "22003" "fixture failure after publisher entry")))
               (rove:ok (equal "22003" (insert-state "INSERT INTO dst SELECT generate_series(1,150)")))
               (rove:ok (equal writes '(64)))
               (setf writes nil
                     (symbol-function 'publish-indexed-insert-batch)
                     (lambda (target relation xid indexes prepared &key branch-scratch inline-toast-p)
                       (declare (ignore target relation xid indexes branch-scratch inline-toast-p))
                       (push (length prepared) writes)
                       nil))
               (rove:ok (equal "23505" (insert-state "INSERT INTO dst SELECT generate_series(1,150)")))
               (rove:ok (equal writes '(1 64))))
          (setf (symbol-function 'publish-indexed-insert-batch) publish
                (symbol-function 'insert-tuple-with-unique) insert)))))

(rove:deftest combo-command-id-snapshot-boundaries
    (let* ((xid 987654321) (combo (make-combo-command-id xid 1 3))
                           (at-delete (make-snapshot-struct :xmin xid :xmax (1+ xid) :xip (list xid) :curcid 3))
                           (before-insert (make-snapshot-struct :xmin xid :xmax (1+ xid) :xip (list xid) :curcid 1))
                           (after-delete (make-snapshot-struct :xmin xid :xmax (1+ xid) :xip (list xid) :curcid 4)))
      (unwind-protect
           (progn
             (rove:ok (= combo (make-combo-command-id xid 1 3)))
             (rove:ok (heap-tuple-visible-p xid xid combo at-delete xid +heap-combo-cid+))
             (rove:ok (not (heap-tuple-visible-p xid xid combo before-insert xid +heap-combo-cid+)))
             (rove:ok (not (heap-tuple-visible-p xid xid combo after-delete xid +heap-combo-cid+)))
             (rove:ok (not (heap-tuple-visible-p xid 0 3 at-delete xid))))
        (forget-combo-command-ids xid))
      (rove:ok (null (gethash xid *combo-command-ids*)))))

(rove:deftest literal-batches-reuse-published-buffers-and-count-only-successes
    (let* ((*backend* (make-backend :database "postgres"))
           (columns (vector (make-pg-column :attnum 1 :name "id" :type :int4)))
           (rows (loop for i below 150
                       collect (list (list :assignment (list :const i :type :int4)
                                           :type :int4 :typmod -1))))
           (publisher (symbol-function 'publish-inline-heap-insert-batch))
           (sizes nil) (writes nil) (first-buffer nil))
      (unwind-protect
           (progn
             (setf (symbol-function 'publish-inline-heap-insert-batch)
                   (lambda (table rel xid tuples &key (return-tids-p t) compaction-scratch-cell)
                     (declare (ignore table rel xid compaction-scratch-cell))
                     (rove:ok (not return-tids-p))
                     (if first-buffer
                         (rove:ok (eq first-buffer (first tuples)))
                         (setf first-buffer (first tuples)))
                     (push (length tuples) sizes)
                     ;; Reject the second batch before it can publish.
                     (unless (= 2 (length sizes))
                       (dolist (tuple tuples)
                         (push (aref (deform-heap-tuple tuple columns) 0) writes))
                       t)))
             (flet ((scalar (expressions environment)
                      (push (eval-subquery-assignment (first expressions) environment) writes)))
               (rove:ok (= 86 (insert-literal-heap-batches nil 9001 3 columns rows #'scalar nil nil))))
             (rove:ok (equal (nreverse sizes) '(64 64 22)))
             (rove:ok (equal (nreverse writes) (loop for i below 150 collect i))))
        (setf (symbol-function 'publish-inline-heap-insert-batch) publisher))))

(rove:deftest literal-heap-preparation-propagates-interrupts
    (let* ((*backend* (make-backend :database "postgres"))
           (columns (vector (make-pg-column :name "n" :attnum 1 :type :numeric)))
           (assignment '(:assignment (:func "factorial" ((:const 5 :type :int8)) :type :numeric)
                         :type :numeric :typmod -1)))
      (flet ((prepared-sqlstate ()
               (handler-case
                   (prepare-literal-heap-insert (list assignment) columns (make-inline-insert-writer columns 3 0 nil))
                 (pg-error (condition) (pg-error-sqlstate condition)))))
        (setf (backend-cancel-pending *backend*) t)
        (rove:ok (equal "57014" (prepared-sqlstate)))
        (rove:ok (null (backend-cancel-pending *backend*)))
        (setf (backend-termination-pending *backend*) t)
        (rove:ok (equal "57P01" (prepared-sqlstate)))
        (rove:ok (null (backend-termination-pending *backend*))))))

(rove:deftest literal-heap-preparation-bounds-array-encoding
    (let ((columns (vector (make-pg-column :name "routes" :attnum 1 :type (sql-array-type :inet))))
          (address (sql-array-input "{2001:db8::1/64,NULL,10.0.0.4/24}" :inet)))
      (flet ((prepare (array)
               (let ((type (sql-array-type :inet)))
                 (prepare-literal-heap-insert
                  (list (list :assignment (list :const array :type type)
                              :type type :typmod -1))
                  columns (make-inline-insert-writer columns 3 0 nil)))))
        (let ((prepared (prepare address)))
          (rove:ok prepared)
          (rove:ok (equalp (aref (deform-heap-tuple (second prepared) columns) 0) address)))
        (let ((wide (sql-array-input
                     (format nil "{~{~a~^,~}}" (make-list 200 :initial-element "2001:db8::1/64"))
                     :inet)))
          (rove:ok (not (inline-insert-values-p (vector wide))))
          (rove:ok (null (prepare wide)))))))

(rove:deftest inline-jsonb-writer-bounds-encoding-and-replays-rows
    (let* ((columns (vector (make-pg-column :name "body" :attnum 1 :type :jsonb)
                            (make-pg-column :name "tag" :attnum 2 :type :varchar)))
           (one (sql-jsonb-input "{\"a\":[1.10,true]}"))
           (two (sql-jsonb-input "{\"a\":[1.1,null]}"))
           (large (make-sql-jsonb (vector (make-string +toast-tuple-target+ :initial-element #\é))))
           (many (make-sql-jsonb (make-array +toast-tuple-target+ :initial-element :json-null)))
           (number (1- (expt 10 (* 3 +toast-tuple-target+))))
           (numeric (make-sql-jsonb (vector number)))
           (bytes (sql-jsonb-to-octets one)))
      (rove:ok (null (sql-numeric-to-packed-octets number :limit +toast-tuple-target+)))
      (rove:ok (zerop (sql-jsonb-compare numeric (sql-jsonb-from-octets (sql-jsonb-to-octets numeric)))))
      (rove:ok (null (sql-jsonb-to-octets one (1- (length bytes)))))
      (rove:ok (equalp bytes (sql-jsonb-to-octets one (length bytes))))
      (dolist (layout (list nil (cons (make-array 2) (make-array 2))))
        (let ((writer (make-inline-insert-writer columns 3 0 layout)))
          (dolist (value (list one one two large one many numeric +null+ one))
            (let* ((row (vector value "é"))
                   (prepared (prepare-literal-heap-insert
                              (list (list :const value :type :jsonb) '(:const "é" :type :varchar))
                              columns writer)))
              (if (or (eq value large) (eq value many) (eq value numeric))
                  (rove:ok (null prepared))
                  (progn
                    (rove:ok (equalp (form-heap-tuple row columns 3 0 0 0 0)
                                     (second prepared)))
                    (unless layout
                      (rove:ok (equalp (nth-value 1 (form-heap-tuple row columns 3 0 0 0 0 t))
                                       (third prepared))))))))))))

(cl-spec:defproperty bound-temporal-offsets-match-interpreter
    ((n (range integer -90000 90000)) (micros (range integer -1000000000 1000000000)))
  (:about bind-scalar-projection)
  (:trials (:normal 256))
  (let* ((span (list :const (make-sql-interval 0 0 micros) :type :interval))
         (scaled (list :binop "*" '(:cast (:col 1 :type :int4) :type :float8 :typmod -1)
                       span :type :interval))
         (exprs (list '(:binop "+" (:const 30 :type :date) (:col 1 :type :int4) :type :date)
                      (list :binop "-" '(:const 0 :type :timestamp) scaled :type :timestamp)
                      (list :binop "+" scaled '(:col 2 :type :timestamptz) :type :timestamptz)))
         (project (bind-scalar-projection (mapcar (lambda (expr) (list :expr expr)) exprs))))
    (and project
         (loop for row in (list (vector n 0) (vector +null+ 5) (vector n +null+)
                                (vector n #x7fffffffffffffff))
               always (equalp (map 'vector (lambda (expr) (eval-expr expr row)) exprs)
                              (car (funcall project row)))))))

(rove:deftest temporal-projections-retain-errors-and-calendar-days
    (unit-check-property 'bound-temporal-offsets-match-interpreter :profile :normal :expected-trials 256 :seed 2411)
  (let* ((division '(:binop "/" (:const 7 :type :int4) (:col 1 :type :int4) :type :int4))
         (expr (list :binop "+" (list :const +null+ :type :date) division :type :date))
         (read (bind-scalar-target expr)))
    (rove:ok (eq +null+ (funcall read #(2))))
    (rove:ok (signals-sqlstate-p "22012" (funcall read #(0)))))
  (let* ((zone (sql-load-timezone "Europe/Warsaw"))
         (start (sql-timestamp-input "2024-03-30 12:00" -1 t zone))
         (calls 0)
         (load-zone (lambda () (incf calls) zone)))
    (rove:ok (= (+ start +sql-microseconds-per-day+)
                (sql-timestamptz-add-interval start (make-sql-interval 0 0 +sql-microseconds-per-day+) nil load-zone)))
    (rove:ok (zerop calls))
    (rove:ok (= (+ start (* 23 3600 1000000))
                (sql-timestamptz-add-interval start (make-sql-interval 0 1 0) nil load-zone)))
    (rove:ok (= calls 1))))

(cl-spec:defproperty bound-jsonb-case-matches-interpreter
    ((n (range integer -90000 90000)) (width (range integer 0 128)))
  (:about bind-scalar-projection)
  (:trials (:normal 256))
  (let* ((body (make-sql-jsonb (vector (make-string width :initial-element #\é) :json-null)))
         (args '((:const "z" :type :text) (:col 1 :type :int4)
                 (:const "é" :type :text) (:col 2 :type :jsonb)
                 (:const "ok" :type :text) (:col 3 :type :bool)))
         (options '(:type :jsonb :typmod -1 :builtin-argument-types (:variadic-any)))
         (object (list* :func "jsonb_build_object" args options))
         (array (list* :func "jsonb_build_array" args options))
         (test '(:binop "<" (:col 1 :type :int4) (:const 0 :type :int4) :type :bool))
         (expr (list :case (list (list test object)) array :type :jsonb))
         (read (bind-scalar-projection (list (list :expr expr)))))
    (and read
         (loop for row in (list (vector n body (oddp n))
                                (vector (- n) +null+ +null+)
                                (vector +null+ body nil))
               always (equalp (sql-jsonb-to-octets (eval-expr expr row))
                              (sql-jsonb-to-octets (svref (car (funcall read row)) 0)))))))

(rove:deftest bound-jsonb-constructor-retains-evaluation-boundaries
    (unit-check-property 'bound-jsonb-case-matches-interpreter :profile :normal :expected-trials 256 :seed 1908)
  (let* ((value :json-true)
         (call '(:func "jsonb_build_array" ((:col 1 :type :jsonb))
                 :type :jsonb :builtin-argument-types (:variadic-any)))
         (expr (list :case (list (list '(:col 2 :type :bool) call)) '(:col 1 :type :jsonb) :type :jsonb))
         (read (bind-scalar-target expr)))
    (dotimes (i 512) (setf value (vector value)))
    (let ((jsonb (make-sql-jsonb value)))
      (rove:ok (eq jsonb (funcall read (vector jsonb nil))))
      (rove:ok (eq jsonb (funcall read (vector jsonb +null+))))
      (rove:ok (handler-case (progn (funcall read (vector jsonb t)) nil)
                 (pg-error (e) (string= "54001" (pg-error-sqlstate e)))))))
  (dolist (call '((:func "jsonb_build_array" ((:col 1 :type :text))
                   :type :jsonb :builtin-argument-types (:variadic-any))
                  (:func "jsonb_build_array" ((:col 1 :type :int4))
                   :type :jsonb :routine-signature ("jsonb_build_array" (:int4)))
                  (:func "jsonb_build_object" ((:const "key" :type :text) (:const 1 :type :int4)
                                               (:const "key" :type :text) (:const 2 :type :int4))
                   :type :jsonb :builtin-argument-types (:variadic-any))))
    (rove:ok (null (bind-jsonb-constructor call)))))

(rove:deftest literal-heap-text-foreign-key-keeps-index-encoding
    (dolist (text (list (make-string 127 :initial-element #\a)
                        "café" (concatenate 'string "a" (string (code-char 0)) "b")))
      (let* ((columns (vector (make-pg-column :name "id" :attnum 1 :type :varchar)))
             (probe (make-child-foreign-key-probe :slots '(0) :types '(:text)))
             (row (vector text)))
        (multiple-value-bind (tuple varlena) (form-heap-tuple row columns 3 0 0 0 1 t)
          (rove:ok (equalp (aref varlena 0) (string->bytes text)))
          (rove:ok (equal (aref (deform-heap-tuple tuple columns) 0) text))
          (multiple-value-bind (key status) (encode-child-foreign-key probe row varlena columns)
            (rove:ok (eq status :key))
            (rove:ok (equalp key (encode-index-key (list text) '(:text)))))))))
