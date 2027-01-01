;;;; on-conflict-tests.lisp -- arbiter namespaces and row-lock lifetime.
(in-package #:pg)

(defun call-with-on-conflict-analysis-fixture (function)
  (let* ((*catalog* (make-catalog))
         (*backend* (make-backend :database "postgres"))
         (database (make-database :name "postgres" :oid 1))
         (table (make-pg-class :name "upsert_fixture" :oid 100 :relfilenode 100
                               :indexes '(101 102)
                               :columns (vector
                                         (make-pg-column :name "id" :attnum 1 :type :int4 :typmod -1)
                                         (make-pg-column :name "value" :attnum 2 :type :int4 :typmod -1)))))
    (setf (gethash "postgres" (catalog-databases *catalog*)) database
          (gethash "upsert_fixture" (database-tables database)) table
          (gethash "upsert_fixture_pkey" (database-indexes database))
          (make-pg-index :name "upsert_fixture_pkey" :oid 101 :table-oid 100 :relfilenode 101
                         :columns '(1) :unique-p t :primary-p t :constraint-p t :constraint-oid 103 :valid-p t)
          (gethash "upsert_fixture_value_key" (database-indexes database))
          (make-pg-index :name "upsert_fixture_value_key" :oid 102 :table-oid 100 :relfilenode 102
                         :columns '(2) :unique-p t :constraint-p t :constraint-oid 104 :valid-p t))
    (funcall function table)))

(defun prepare-test-upsert (table target)
  (let ((sql (format nil "INSERT INTO upsert_fixture VALUES (1,2) ON CONFLICT ~a DO NOTHING" target)))
    (prepare-on-conflict table (getf (first (parse-statements sql)) :on-conflict) nil)))

(defun add-test-upsert-index (table definition)
  (let* ((sql (format nil "CREATE UNIQUE INDEX only_live ON upsert_fixture ~a" definition))
         (index (make-analyzed-index-object 105 "only_live" table (first (parse-statements sql)))))
    (setf (gethash "only_live" (database-indexes (current-database))) index
          (pg-index-valid-p index) t)
    (push 105 (pg-class-indexes table))
    index))

(cl-spec:defproperty on-conflict-partial-boundary
    ((cut (range integer 1 1000)) (delta (range integer -1 1)))
  (:about prepare-on-conflict)
  (:trials (:normal 64))
  (call-with-on-conflict-analysis-fixture
   (lambda (table)
     (add-test-upsert-index table (format nil "((value * 2)) WHERE id >= ~d" cut))
     (let ((target (format nil "((value * 2)) WHERE id >= ~d" (+ cut delta))))
       (handler-case
           (and (equal '(105) (getf (prepare-test-upsert table target) :arbiters))
                (>= delta 0))
         (pg-error (e) (and (< delta 0) (equal (pg-error-sqlstate e) "42P10"))))))))

(cl-spec:defproperty on-conflict-disjunctive-boundary
    ((cut (range integer 3 999))
     (first (range integer -2 2))
     (second (range integer -2 2)))
  (:about prepare-on-conflict index-predicate-implied-p)
  (:trials (:normal 64))
  (call-with-on-conflict-analysis-fixture
   (lambda (table)
     (add-test-upsert-index table (format nil "((value * 2)) WHERE id >= ~d" cut))
     (let ((target (format nil "((value * 2)) WHERE id = ~d OR (value > 0 AND id >= ~d)"
                           (+ cut first) (+ cut second))))
       (handler-case
           (and (equal '(105) (getf (prepare-test-upsert table target) :arbiters))
                (>= (min first second) 0))
         (pg-error (e) (and (< (min first second) 0) (equal (pg-error-sqlstate e) "42P10"))))))))

(rove:deftest on-conflict-partial-expression-keys
    (unit-check-property 'on-conflict-partial-boundary)
  (unit-check-property 'on-conflict-disjunctive-boundary)
  (call-with-on-conflict-analysis-fixture
   (lambda (table)
     (let ((index (add-test-upsert-index table "(id, (value * 2)) WHERE id >= 3")))
       (dolist (key '("((value * 2), id) WHERE id >= 4 AND value <> 0"
                      "(id, id, (value * 2), (value * 2)) WHERE id >= 3"))
         (let ((conflict (prepare-test-upsert table key)))
           (rove:ok (equal '(105) (getf conflict :arbiters)) key)))
       (dolist (key '("(id, (value * 2))" "(id, (value * 2)) WHERE id >= 2"
                      "((value * 2)) WHERE id >= 3" "(id, (value * 3)) WHERE id >= 3"))
         (rove:ok (signals-sqlstate-p "42P10" (prepare-test-upsert table key)) key))
       (let* ((target "(id, (value * 2)) WHERE id >= 3")
              (conflict (prepare-test-upsert table target)))
         (setf (pg-index-valid-p index) nil)
         (rove:ok (signals-sqlstate-p "42P10" (refresh-on-conflict-arbiters table conflict)))
         (setf (pg-index-valid-p index) t)
         (refresh-on-conflict-arbiters table conflict)
         (setf (pg-index-valid-p index) nil)
         (refresh-on-conflict-arbiters table conflict)
         (rove:ok (equal '(105) (getf conflict :arbiters)))
         (rove:ok (signals-sqlstate-p "42P10" (prepare-test-upsert table target))))))))

(rove:deftest on-conflict-target-qualifiers
    (call-with-on-conflict-analysis-fixture
     (lambda (table)
       (rove:ok (equal '(101) (getf (prepare-test-upsert table "(id pg_catalog.int4_ops)") :arbiters)))
       (dolist (key '("(id COLLATE \"C\")" "(id int8_ops)" "(id, id int2_ops)"
                      "(id ASC)" "(id NULLS LAST)"))
         (rove:ok (signals-sqlstate-p "42P10" (prepare-test-upsert table key)) key))
       (rove:ok (signals-sqlstate-p "42704" (prepare-test-upsert table "(id bogus_ops)"))))))

(rove:deftest on-conflict-arbiter-inference
    (call-with-on-conflict-analysis-fixture
     (lambda (table)
       (dolist (case '(("INSERT INTO upsert_fixture VALUES(1,2) ON CONFLICT DO NOTHING" (101 102))
                       ("INSERT INTO upsert_fixture VALUES(1,2) ON CONFLICT(id) DO NOTHING" (101))
                       ("INSERT INTO upsert_fixture VALUES(1,2) ON CONFLICT(id,id) DO NOTHING" (101))
                       ("INSERT INTO upsert_fixture VALUES(1,2) ON CONFLICT ON CONSTRAINT upsert_fixture_value_key DO NOTHING" (102))))
         (let* ((ast (first (parse-statements (first case))))
                (conflict (prepare-on-conflict table (getf ast :on-conflict) nil)))
           (rove:ok (equal (second case) (getf conflict :arbiters)) (first case)))))))

(rove:deftest on-conflict-inference-ignores-duplicate-index-columns
    (call-with-on-conflict-analysis-fixture
     (lambda (table)
       (let* ((index (find-index-by-oid 101))
              (valid (first (parse-statements
                             "INSERT INTO upsert_fixture VALUES(1,2) ON CONFLICT(id) DO NOTHING")))
              (invalid (first (parse-statements
                               "INSERT INTO upsert_fixture VALUES(1,2) ON CONFLICT(id,value) DO NOTHING"))))
         (setf (pg-index-columns index) '(1 1))
         (let ((conflict (prepare-on-conflict table (getf valid :on-conflict) nil)))
           (rove:ok (equal '(101) (getf conflict :arbiters)))
           (refresh-on-conflict-arbiters table conflict)
           (rove:ok (equal '(101) (getf conflict :arbiters)))
           (setf (pg-index-columns index) '(1 2))
           (rove:ok (signals-sqlstate-p "42P10" (refresh-on-conflict-arbiters table conflict))))
         (setf (pg-index-columns index) '(1 1))
         (rove:ok (signals-sqlstate-p "42P10" (prepare-on-conflict table (getf invalid :on-conflict) nil)))))))

(rove:deftest on-conflict-refresh-targetless-new-index
    (call-with-on-conflict-analysis-fixture
     (lambda (table)
       (let* ((ast (first (parse-statements
                           "INSERT INTO upsert_fixture VALUES(1,2) ON CONFLICT DO NOTHING")))
              (conflict (prepare-on-conflict table (getf ast :on-conflict) nil))
              (database (current-database)))
         (rove:ok (equal '(101 102) (sort (copy-list (getf conflict :arbiters)) #'<)))
         ;; An index build can publish while a reader waits to upgrade to writer.
         (setf (gethash "published_id_key" (database-indexes database))
               (make-pg-index :name "published_id_key" :oid 103 :table-oid 100
                              :relfilenode 103 :columns '(1) :unique-p t :valid-p t)
               (pg-class-indexes table) '(101 102 103))
         (refresh-on-conflict-arbiters table conflict)
         (rove:ok (equal '(101 102 103)
                         (sort (copy-list (getf conflict :arbiters)) #'<))
                  "Targetless DO NOTHING includes the newly published index")))))

(rove:deftest on-conflict-refresh-inferred-index-replacement
    (call-with-on-conflict-analysis-fixture
     (lambda (table)
       (let* ((ast (first (parse-statements
                           "INSERT INTO upsert_fixture VALUES(1,2) ON CONFLICT(id,id) DO UPDATE SET value=excluded.value")))
              (conflict (prepare-on-conflict table (getf ast :on-conflict) nil))
              (sets (getf conflict :sets))
              (targets (getf conflict :targets)))
         (setf (gethash "replacement_id_key" (database-indexes (current-database)))
               (make-pg-index :name "replacement_id_key" :oid 103 :table-oid 100
                              :relfilenode 103 :columns '(1) :unique-p t :valid-p t)
               (pg-class-indexes table) '(102 103))
         (refresh-on-conflict-arbiters table conflict)
         (rove:ok (equal '(103) (getf conflict :arbiters))
                  "Inference resolves the replacement index from stored attnums")
         (rove:ok (eq sets (getf conflict :sets)))
         (rove:ok (eq targets (getf conflict :targets))
                  "Refreshing arbiters preserves the analyzed expression objects")
         (setf (pg-class-indexes table) '(102))
         (let ((caught nil))
           (handler-case (refresh-on-conflict-arbiters table conflict)
             (pg-error (condition) (setf caught (pg-error-sqlstate condition))))
           (rove:ok (equal "42P10" caught)
                    "Dropping the final matching index fails before mutation"))))))

(rove:deftest on-conflict-refresh-constraint-ownership
    (call-with-on-conflict-analysis-fixture
     (lambda (table)
       (let* ((ast (first (parse-statements
                           "INSERT INTO upsert_fixture VALUES(1,2) ON CONFLICT ON CONSTRAINT upsert_fixture_value_key DO NOTHING")))
              (conflict (prepare-on-conflict table (getf ast :on-conflict) nil)))
         (setf (gethash "upsert_fixture_value_key" (database-indexes (current-database)))
               (make-pg-index :name "upsert_fixture_value_key" :oid 104 :table-oid 100
                              :relfilenode 104 :columns '(2) :unique-p t
                              :constraint-p t :valid-p t)
               (pg-class-indexes table) '(101 104))
         (refresh-on-conflict-arbiters table conflict)
         (rove:ok (equal '(104) (getf conflict :arbiters)))
         (setf (pg-index-constraint-p
                (gethash "upsert_fixture_value_key" (database-indexes (current-database))))
               nil)
         (let ((caught nil))
           (handler-case (refresh-on-conflict-arbiters table conflict)
             (pg-error (condition) (setf caught (pg-error-sqlstate condition))))
           (rove:ok (equal "42704" caught)
                    "A same-named standalone unique index is not a constraint"))))))

(rove:deftest on-conflict-target-and-excluded-namespaces
    (call-with-on-conflict-analysis-fixture
     (lambda (table)
       (let* ((ast (first (parse-statements
                           "INSERT INTO upsert_fixture AS target VALUES(1,2) ON CONFLICT(id) DO UPDATE SET value=target.value+excluded.value WHERE excluded.id=target.id")))
              (conflict (prepare-on-conflict table (getf ast :on-conflict) "target"))
              (old #(1 10))
              (environment (concatenate 'vector old #(1 3))))
         (rove:ok (equalp #(1 13) (on-conflict-update-values table conflict old environment)))
         (rove:ok (true-p (eval-expr (getf (getf conflict :where-target) :expr) environment)))
         (rove:ok (= 2 (length (getf conflict :targets)))))
       (let ((scope (on-conflict-expression-scope table nil)) (caught nil))
         (handler-case (analyze-expr '(:column "value") scope)
           (pg-error (condition) (setf caught condition)))
         (rove:ok (and caught (string= "42702" (pg-error-sqlstate caught)))
                  "Unqualified names shared by target and EXCLUDED are ambiguous")))))

(rove:deftest on-conflict-array-partial-assignments
    (call-with-on-conflict-analysis-fixture
     (lambda (table)
       (setf (pg-column-type (aref (pg-class-columns table) 1)) :jsonb-array)
       (let* ((ast (first (parse-statements
                           "INSERT INTO upsert_fixture AS t VALUES(1,ARRAY['1'::jsonb,'2'::jsonb]) ON CONFLICT(id) DO UPDATE SET value[1:1]=ARRAY[excluded.value[2]],value[2]=t.value[1]")))
              (conflict (prepare-on-conflict table (getf ast :on-conflict) "t"))
              (old-array (make-sql-array :element-type-id :jsonb
                                         :elements (vector (sql-jsonb-input "1") (sql-jsonb-input "2"))
                                         :dimensions '(2) :lower-bounds '(1)))
              (excluded-array (make-sql-array :element-type-id :jsonb
                                              :elements (vector (sql-jsonb-input "8") (sql-jsonb-input "9"))
                                              :dimensions '(2) :lower-bounds '(1)))
              (new (on-conflict-update-values table conflict (vector 1 old-array)
                                              (vector 1 old-array 1 excluded-array)))
              (elements (sql-array-elements (aref new 1))))
         (rove:ok (string= "9" (sql-jsonb-output (aref elements 0))))
         (rove:ok (string= "1" (sql-jsonb-output (aref elements 1))))
         (rove:ok (string= "1" (sql-jsonb-output (aref (sql-array-elements old-array) 0))))))))

(rove:deftest on-conflict-excluded-alias-is-ambiguous
    (call-with-on-conflict-analysis-fixture
     (lambda (table)
       (let ((scope (on-conflict-expression-scope table "excluded")) (caught nil))
         (handler-case (analyze-expr '(:column "excluded" "value") scope)
           (pg-error (condition) (setf caught condition)))
         (rove:ok (and caught (string= "42P09" (pg-error-sqlstate caught))))))))

(cl-spec:defproperty conflict-claims-follow-savepoints
    ((kept (range integer 1 32)) (added (range integer 1 48)) (slot (range integer 1 32)))
  (:about claim-on-conflict-row-lock)
  (:trials (:normal 128))
  (let ((*on-conflict-row-locks* (make-hash-table :test #'equal))
        (*on-conflict-xid-row-locks* (make-hash-table :test #'eql))
        (*active-xids* '(11 12)))
    (flet ((claim (block xid) (claim-on-conflict-row-lock 100 block slot xid)))
      (and (loop for i below kept always (null (claim i 11)))
           (let ((checkpoint (on-conflict-row-lock-checkpoint 11)))
             (and (loop for i downfrom (1- kept) to 0 always (null (claim i 11)))
                  (eq checkpoint (on-conflict-row-lock-checkpoint 11))
                  (loop for i from kept below (+ kept added) always (null (claim i 11)))
                  (loop for i below (+ kept added)
                        always (and (null (claim i 11)) (eql 11 (claim i 12))))
                  (= (+ kept added) (length (on-conflict-row-lock-checkpoint 11)))
                  (progn (release-on-conflict-row-locks 11 checkpoint)
                         (eq checkpoint (on-conflict-row-lock-checkpoint 11)))
                  (loop for i below kept always (eql 11 (claim i 12)))
                  (loop for i from kept below (+ kept added) always (null (claim i 12)))
                  (progn (release-on-conflict-row-locks 11)
                         (= added (hash-table-count *on-conflict-row-locks*)))
                  (loop for i from kept below (+ kept added)
                        always (eql 12 (on-conflict-row-lock-owner 100 i slot 11)))
                  (progn (release-on-conflict-row-locks 12)
                         (zerop (hash-table-count *on-conflict-row-locks*)))
                  (zerop (hash-table-count *on-conflict-xid-row-locks*))))))))

(rove:deftest repeated-conflict-claims-survive-savepoint-rollback
    (unit-check-property 'conflict-claims-follow-savepoints :seed 3628))

(rove:deftest on-conflict-row-lock-lifetime
    (let ((*on-conflict-row-locks* (make-hash-table :test #'equal))
          (*on-conflict-xid-row-locks* (make-hash-table :test #'eql))
          (*active-xids* '(11 12)))
      (rove:ok (null (claim-on-conflict-row-lock 100 0 1 11)))
      (rove:ok (= 11 (claim-on-conflict-row-lock 100 0 1 12)))
      (rove:ok (null (claim-on-conflict-row-lock 100 0 2 12)))
      (release-on-conflict-row-locks 11)
      (rove:ok (null (on-conflict-row-lock-owner 100 0 1 12)))
      (rove:ok (null (claim-on-conflict-row-lock 100 0 1 12)))
      (release-on-conflict-row-locks 12)
      (rove:ok (zerop (hash-table-count *on-conflict-row-locks*)))
      (rove:ok (zerop (hash-table-count *on-conflict-xid-row-locks*)))))

(rove:deftest on-conflict-stale-lock-owner-does-not-remove-successor
    (let ((*on-conflict-row-locks* (make-hash-table :test #'equal))
          (*on-conflict-xid-row-locks* (make-hash-table :test #'eql))
          (*active-xids* '(11 12)))
      (claim-on-conflict-row-lock 100 0 1 11)
      (setf *active-xids* '(12))
      (rove:ok (null (claim-on-conflict-row-lock 100 0 1 12)))
      (release-on-conflict-row-locks 11)
      (rove:ok (= 12 (gethash '(100 0 1) *on-conflict-row-locks*)))
      (release-on-conflict-row-locks 12)
      (rove:ok (zerop (hash-table-count *on-conflict-row-locks*)))))
