(in-package #:pg)

(rove:deftest joined-dml-source-shifts-only-local-column-operands
    (let* ((source '(:col 2 :type :int4))
           (literal (list :const source :type :text))
           (outer (list :outer-ref 1 source))
           (expression (list :func "f" (list source literal outer) :saved source))
           (shifted (shift-dml-source-expression expression 3)))
      (destructuring-bind (column unchanged-literal unchanged-outer) (third shifted)
        (rove:ok (equal column '(:col 5 :type :int4)))
        (rove:ok (= 2 (second source)))
        (rove:ok (eq source (second unchanged-literal)))
        (rove:ok (eq source (third unchanged-outer)))
        (rove:ok (eq source (getf (cdddr shifted) :saved))))))

(rove:deftest joined-dml-parser
    (dolist (sql '("UPDATE dst d SET v=s.v FROM src s WHERE d.id=s.id RETURNING d.*,s.*"
                   "DELETE FROM dst d USING src s WHERE d.id=s.id RETURNING *"))
      (let ((ast (first (parse-statements sql))))
        (rove:ok (equal "src" (getf (getf ast :dml-source) :from)))
        (rove:ok (equal "d" (getf ast :alias)))
        (rove:ok (getf ast :returning)))))

(defmacro with-joined-dml-test-catalog (&body body)
  `(let* ((*catalog* (make-catalog))
          (*backend* (make-backend :database "postgres"))
          (database (make-database :name "postgres" :oid 1)))
     (setf (gethash "postgres" (catalog-databases *catalog*)) database)
     (loop for name in '("dst" "src") for oid from 9001
           do (setf (gethash name (database-tables database))
                    (make-pg-class :oid oid :name name :relfilenode oid
                                   :columns (vector (make-pg-column :name "id" :type :int4 :attnum 1)
                                                    (make-pg-column :name "v" :type :int4 :attnum 2)))))
     ,@body))

(rove:deftest dml-rechecks-both-toast-files-after-index-admission
    (with-joined-dml-test-catalog
        (let* ((table (gethash "dst" (database-tables database)))
               (toast (make-pg-toast :relfilenode 9010 :index-relfilenode 9011))
               (take (symbol-function 'call-with-btree-relation-locks)))
          (setf (pg-class-toast table) toast)
          (multiple-value-bind (indexes nodes captured files) (capture-insert-indexes table)
            (rove:ok (equal nodes '(9011)))
            (rove:ok (insert-indexes-current-p table indexes :toast captured :toast-nodes files))
            (setf (pg-toast-relfilenode toast) 9020)
            (rove:ok (signals-sqlstate-p
                      "0A000" (insert-indexes-current-p table indexes :toast captured :toast-nodes files)))
            (setf (pg-toast-relfilenode toast) 9010))
          (unwind-protect
               (progn
                 (setf (symbol-function 'call-with-btree-relation-locks)
                       (lambda (nodes function)
                         (assert (equal nodes '(9011)))
                         (funcall take nodes
                                  (lambda ()
                                    (setf (pg-toast-index-relfilenode toast) 9021)
                                    (funcall function)))))
                 (rove:ok (signals-sqlstate-p "40001" (delete-toast-pointers table '(:unread) 44 0))))
            (setf (symbol-function 'call-with-btree-relation-locks) take)))))

(rove:deftest dml-index-probe-requires-complete-unique-coverage
    (with-joined-dml-test-catalog
        (let* ((table (gethash "dst" (database-tables database)))
               (index (make-pg-index :name "dst_key" :oid 9003 :table-oid 9001
                                     :columns '(1) :unique-p t :valid-p t)))
          (setf (gethash "dst_key" (database-indexes database)) index
                (pg-class-indexes table) '(9003))
          (rove:ok (eq index (dml-unique-equality-index table 1)))
          (rove:ok (null (dml-unique-equality-index table 2)))
          (dolist (options '((:valid-p nil) (:ready-p nil) (:live-p nil) (:unique-p nil)
                             (:columns (1 2)) (:predicate (:bool t))
                             (:expression-keys ((:col 1 :type :int4)))))
            (let ((args (list :columns '(1) :unique-p t :valid-p t)))
              (setf (getf args (first options)) (second options)
                    (gethash "dst_key" (database-indexes database))
                    (apply #'make-pg-index :oid 9003 :table-oid 9001 args)))
            (rove:ok (null (dml-unique-equality-index table 1)) (format nil "~s" options))))))

(rove:deftest joined-dml-analysis-namespaces
    (with-joined-dml-test-catalog
        (let* ((prepared (prepare-dml-subqueries
                          (first (parse-statements
                                  "UPDATE dst d SET v=s.v FROM src s WHERE d.id=s.id RETURNING *,old.v,new.v"))))
               (targets (getf prepared :returning)))
          (rove:ok (getf prepared :dml-source-plan))
          (rove:ok (equal '(1 2 7 8 4 6)
                          (mapcar (lambda (target) (second (getf target :expr))) targets)))
          (rove:ok (null (select-scope-analysis-frame (getf prepared :scope)))))))

(rove:deftest joined-dml-hidden-target-and-ambiguity
    (with-joined-dml-test-catalog
        (dolist (case '(("UPDATE dst d SET v=q.id FROM (SELECT d.id) q" . "42P01")
                        ("UPDATE dst d SET v=q.id FROM LATERAL(SELECT d.id) q" . "42P10")
                        ("DELETE FROM dst d USING LATERAL(SELECT id) q" . "42P10")
                        ("UPDATE dst d SET v=id FROM src s" . "42702")
                        ("DELETE FROM dst d USING src d" . "42712")))
          (rove:ok (equal (cdr case)
                          (handler-case (progn (prepare-dml-subqueries (first (parse-statements (car case)))) nil)
                            (pg-error (error) (pg-error-sqlstate error))))
                   (car case)))))

(rove:deftest joined-dml-shift-preserves-merged-columns
    (let* ((expression '(:coalesce ((:col 1 :type :int4) (:col 3 :type :int4)) :type :int4))
           (shifted (shift-dml-source-expression expression 6)))
      (rove:ok (equal shifted '(:coalesce ((:col 7 :type :int4) (:col 9 :type :int4)) :type :int4)))
      (rove:ok (= 1 (second (first (second expression)))))))

(rove:deftest prepared-temporal-qualification-preserves-short-circuit
    (let* ((test '(:binop "<" (:col 1 :type :date)
                   (:binop "+" (:const 0 :type :date) (:const 2147483647 :type :int4)
                    :type :date)))
           (qual (prepared-row-qualification (list :and
                                                   '(:binop "=" (:col 2 :type :int4) (:const 1 :type :int4))
                                                   test))))
      (rove:ok (functionp qual))
      (rove:ok (null (funcall qual #(0 0))))
      (rove:ok (rove:signals (funcall qual #(0 1)) 'pg-error))))

(rove:deftest prepared-row-membership-preserves-sql-null
    (dolist (negated-p '(nil t))
      (let* ((expression
               (list :in nil nil negated-p
                     :array-left '(:col 1 :type :int8)
                     :array-items (list '(:const 3 :type :int8) (list :const +null+))))
             (qualification (prepared-row-qualification expression)))
        (rove:ok (functionp qualification))
        (dolist (value (list 3 4 +null+))
          (let ((row (vector value)))
            (rove:ok (eq (funcall qualification row) (eval-in-expression expression row))))))))

(rove:deftest update-batch-reuses-only-successor-storage
    (with-joined-dml-test-catalog
        (let* ((table (gethash "dst" (database-tables database)))
               (columns (pg-class-columns table))
               (prepared (prepare-dml-subqueries
                          (first (parse-statements "UPDATE dst SET id=v+1, v=id"))))
               (sets (getf prepared :sets))
               (workspace (make-inline-update-workspace columns 3)))
          (flet ((batch (a b)
                   (prepare-inline-update-rows table (list (make-htup :values a) (make-htup :values b))
                                               sets 3 workspace)))
            (let* ((old (vector 1 4))
                   (rows (batch old #(2 5)))
                   (values (first (first rows)))
                   (bytes (second (first rows))))
              (rove:ok (equalp (mapcar #'first rows) '(#(5 1) #(6 2))))
              (rove:ok (equalp bytes (form-heap-tuple #(5 1) columns 3 0 0 0 0)))
              (rove:ok (null (batch old #(2 2147483647))))
              (rove:ok (equalp old #(1 4)))
              (let ((next (batch #(9 2) #(7 3))))
                (rove:ok (eq (first rows) (first next)))
                (rove:ok (eq values (first (first next))))
                (rove:ok (eq bytes (second (first next))))
                (rove:ok (equalp values #(3 9)))
                (rove:ok (equalp bytes (form-heap-tuple #(3 9) columns 3 0 0 0 0)))))))))

(rove:deftest update-batch-copies-typed-scalars
    (with-joined-dml-test-catalog
        (let* ((table (gethash "dst" (database-tables database)))
               (columns (pg-class-columns table))
               (column (aref columns 1)))
          (loop for (type val) in '((:numeric "1234.0100") (:uuid "7f73dc75-12bb-43ca-9fb9-000000000240")
                                    (:bool "true") (:timetz "02:08:59+01"))
                do (setf (pg-column-type column) type (pg-column-typmod column) -1)
                   (let* ((sql (format nil "UPDATE dst SET v='~a' WHERE id%16=0" val))
                          (sets (getf (prepare-dml-subqueries (first (parse-statements sql))) :sets))
                          (writer (make-inline-update-workspace columns 3))
                          (original (vector 16 +null+))
                          (old (make-htup :values original))
                          (rows (prepare-inline-update-rows table (list old) sets 3 writer))
                          (value (subquery-update-values table sets original)))
                     (rove:ok (every #'inline-update-assignment-p sets))
                     (rove:ok (eq +null+ (aref original 1)))
                     (rove:ok (equalp (caar rows) value))
                     (rove:ok (equalp (second (first rows))
                                      (form-heap-tuple value columns 3 0 (backend-command-id *backend*) 0 0))))))))

(rove:deftest update-batches-only-direct-text-concatenation
    (with-joined-dml-test-catalog
        (let* ((table (gethash "dst" (database-tables database)))
               (column (aref (pg-class-columns table) 1)))
          (setf (pg-column-type column) :varchar
                (pg-column-typmod column) 12)
          (flet ((assignments (sql)
                   (getf (prepare-dml-subqueries (first (parse-statements sql))) :sets)))
            (let* ((sets (assignments "UPDATE dst SET v=v||' hi'"))
                   (a (make-htup :values (vector 1 "café")))
                   (b (make-htup :values (vector 2 "longer"))))
              (rove:ok (every #'inline-update-assignment-p sets))
              (rove:ok (equalp (caar (prepare-inline-update-rows table (list a) sets 3)) #(1 "café hi")))
              ;; Reject the batch with its input intact for scalar replay.
              (rove:ok (null (prepare-inline-update-rows table (list a b) sets 3)))
              (rove:ok (equalp (htup-values a) #(1 "café"))))
            (rove:ok (every #'inline-update-assignment-p (assignments "UPDATE dst SET v='hi '||v")))
            (rove:ok (not (every #'inline-update-assignment-p
                                 (assignments "UPDATE dst SET v=lower(v)||'hi'"))))
            (rove:ok (not (every #'inline-update-assignment-p
                                 (assignments "UPDATE dst SET v=v||current_setting('work_mem')"))))))))

(defun test-dml-page-range (condition type values &optional (combined-p t))
  (with-joined-dml-test-catalog
      (let ((columns (pg-class-columns (gethash "dst" (database-tables database)))))
        (setf (pg-column-type (aref columns 0)) type)
        (let* ((sql (concatenate 'string "DELETE FROM dst WHERE " condition))
               (prepared (prepare-dml-subqueries (first (parse-statements sql))))
               (where (or (getf prepared :dml-row-where) (getf prepared :where)))
               (filter (prepare-dml-prefix-filter
                        columns where (lambda (row)
                                        (unless (eq (aref row 0) +null+)
                                          (error "Canonical integer row reached the scalar fallback"))
                                        (true-p (eval-expr where row))))))
          (and filter
               (eql combined-p (not (null (nth-value 1 (dml-integer-page-tests where)))))
               (loop for value in values
                     for row = (vector value 1)
                     for bytes = (form-heap-tuple row columns +frozen-xid+ 0 0 0 0)
                     always (eql (true-p (eval-expr where row))
                                 (funcall filter bytes 0 (length bytes)
                                          (page-u16 bytes +heap-tuple-infomask-off+)))))))))

(cl-spec:defproperty dml-page-range-matches-expression
    ((lo (range integer -300 300)) (hi (range integer -300 300))
                                   (flags (range integer 0 11)))
  (:about dml-integer-page-tests)
  (:trials (:normal 64))
  (let ((type (aref #(:int2 :int4 :int8) (ash flags -2))))
    (test-dml-page-range
     (format nil "~d ~a id AND id ~a ~d AND id%5<>-2" lo
             (if (logbitp 0 flags) "<" "<=") (if (logbitp 1 flags) "<" "<=") hi)
     type (list (1- lo) lo (1+ lo) (1- hi) hi (1+ hi) -2 0 +null+))))

(rove:deftest dml-range-bounds-and-residuals
    (unit-check-property 'dml-page-range-matches-expression)
  (rove:ok (test-dml-page-range "id::bigint < 8 AND -2 <= id::bigint" :int2
                                (list -4 -2 -1 1 4 9 +null+)))
  (dolist (condition '("id>9223372036854775807 AND id>=0"
                       "id < -9223372036854775808 AND id<>0"
                       "id >= -10 AND 5>id AND id>=-4 AND -2=id%3"
                       "id<>1 AND 9223372036854775806 < id"))
    (rove:ok (test-dml-page-range condition :int8
                                  (list +int8-min+ -11 -5 -4 -2 0 1 4 5 +int8-max+ +null+))
             condition))
  (dolist (condition '("id>0 AND v<3" "id%3<>1 AND id=2"))
    (rove:ok (test-dml-page-range condition :int8 (list -2 0 1 2 +null+) nil) condition)))

(rove:deftest delete-density-cannot-carry-visibility-between-pages
    ;; Pages 2 and 3 contain this command's own inserts. One immediately
    ;; follows two sparse pages and one follows a dense page.
    (with-smgr-test-store
        (with-joined-dml-test-catalog
            (let* ((*wal-ready* nil)
                   (*smgr-clean-limit-pages* 0)
                   (*current-snapshot* (make-snapshot-struct :xmin 44 :xmax 45 :curcid 1))
                   (table (gethash "dst" (database-tables database)))
                   (columns (pg-class-columns table))
                   (node (pg-class-relfilenode table))
                   (acquire (symbol-function 'acquire-delete-scan-page))
                   (mapped nil)
                   (seen (vector 0 0 0 0 0 0)))
              (smgr-create node)
              (setf (backend-xid *backend*) 44)
              (loop for count in '(2 3 130 1 100 2) for block from 0
                    for page = (page-init)
                    do (loop for slot from 1 to count
                             for tuple = (form-heap-tuple (vector slot block) columns
                                                          (if (and (member block '(2 3)) (= slot 1))
                                                              44 +frozen-xid+) 0 1 0 0)
                             do (heap-page-add-tuple page tuple block nil))
                       (smgr-write node block page)
                       (unless (member block '(2 3)) (visibilitymap-mark-visible node block)))
              (let ((*wal-ready* t))
                (flet ((protect (registration)
                         (sb-thread:with-mutex (*xid-lock*)
                           (register-active-snapshot *current-snapshot* registration))))
                  (with-statement-snapshot (snapshot #'protect)
                    (unwind-protect
                         (progn
                           (setf (symbol-function 'acquire-delete-scan-page)
                                 (lambda (handle node block &optional window)
                                   (push block mapped)
                                   (funcall acquire handle node block window)))
                           (heapam-scan node columns *current-snapshot*
                                        (lambda (block slot) (declare (ignore slot)) (incf (aref seen block)))
                                        :tid-only-p t :claim-pages-p t))
                      (setf (symbol-function 'acquire-delete-scan-page) acquire)))))
              (rove:ok (equalp seen #(2 3 129 0 100 2)))
              (rove:ok (equal (nreverse mapped) '(0 3 5)))))))

(rove:deftest delete-batches-with-nonthrowing-integer-qualifications
    (with-joined-dml-test-catalog
        (flet ((batchable-p (sql)
                 (let* ((prepared (prepare-dml-subqueries (first (parse-statements sql))))
                        (where (or (getf prepared :dml-row-where) (getf prepared :where))))
                   (multiple-value-bind (admitted last-slot) (batch-integer-qualification-p where)
                     (values admitted last-slot where)))))
          (loop for (sql expected-slot) in
                '(("DELETE FROM dst" -1)
                  ("DELETE FROM dst WHERE true" -1)
                  ("DELETE FROM dst WHERE id % 2 = 0 AND v > 0" 1)
                  ("DELETE FROM dst WHERE v > 0 AND id % 2 = 0" 1)
                  ("DELETE FROM dst WHERE NOT(id % 2::bigint = 0)" 0)
                  ("DELETE FROM dst WHERE id % 3 = -2 OR v < 0" 1))
                do (multiple-value-bind (batchable-p last-slot where) (batchable-p sql)
                     (rove:ok batchable-p)
                     (rove:ok (= last-slot expected-slot))
                     (when where
                       (let ((evaluate (prepared-row-qualification where t)))
                         (dolist (row (list (vector -2 1) (vector -1 -1) (vector 2 0)
                                            (vector +null+ -1) (vector 1 +null+)
                                            (vector +null+ +null+)))
                           (rove:ok (eql (eval-expr where row) (funcall evaluate row))))))))
          (dolist (sql '("DELETE FROM dst WHERE id % 0 = 0"
                         "DELETE FROM dst WHERE id = 1 OR 10 / (id - 2) > 0"
                         "DELETE FROM dst WHERE id::smallint = 1"))
            (rove:ok (not (batchable-p sql)))))))

(cl-spec:defproperty delete-projection-matches-returning
    ((a (range integer -5000 5000))
     (b (range integer -5000 5000))
     (flags (range integer 0 15)))
  (:about delete-page-batch-plan)
  (:trials (:normal 64))
  (with-joined-dml-test-catalog
      (let* ((*dml-returning-spool* :spool)
             (single (logbitp 0 flags))
             (qualified (logbitp 1 flags))
             (sql (concatenate 'string "DELETE FROM dst"
                               (if qualified " WHERE v>0" "")
                               (if single " RETURNING id" " RETURNING v,id,v")))
             (prepared (prepare-dml-subqueries (first (parse-statements sql))))
             (where (or (getf prepared :dml-row-where) (getf prepared :where)))
             (id (if (logbitp 2 flags) +null+ a))
             (v (if (logbitp 3 flags) +null+ b)))
        (multiple-value-bind (admitted last project)
            (delete-page-batch-plan prepared where #(id v))
          (and admitted (= last (if (and single (not qualified)) 0 1))
               (let* ((row (vector id v))
                      (result (funcall project row nil)))
                 (fill row :overwritten)
                 (funcall project row nil)
                 (equalp result (if single (vector id) (vector v id v)))))))))

(rove:deftest delete-batches-use-only-private-old-row-projections
    (unit-check-property 'delete-projection-matches-returning :profile :normal :seed 280717 :expected-trials 64)
  (with-joined-dml-test-catalog
      (flet ((batchable-p (sql)
               (let ((prepared (prepare-dml-subqueries (first (parse-statements sql)))))
                 (delete-page-batch-plan prepared (getf prepared :where) #(id v)))))
        (let ((sql "DELETE FROM dst RETURNING id"))
          (rove:ok (not (batchable-p sql)))
          (let ((*dml-returning-spool* :spool))
            (rove:ok (batchable-p sql))
            (let ((*dml-returning-receiver* #'identity))
              (rove:ok (not (batchable-p sql))))
            (let ((*datum-origin-capture* t))
              (rove:ok (not (batchable-p sql))))
            (dolist (statement '("DELETE FROM dst RETURNING old.id"
                                 "DELETE FROM dst RETURNING new.v"
                                 "DELETE FROM dst RETURNING id+1"
                                 "DELETE FROM dst WHERE id % 0=1 RETURNING v"))
              (rove:ok (not (batchable-p statement)))))))))

(cl-spec:defproperty bounded-delete-blocks-follow-index-tids
    ((lo (range integer -4 23))
     (hi (range integer 0 29))
     (exclusive (range integer 0 3)))
  (:about btree-scan-next-tid)
  (:trials (:normal 40))
  (with-smgr-test-store
      (let ((node 8147)
            (tids nil)
            (*wal-ready* nil))
        (flet ((key (i) (encode-index-key (list i) '(:int8))))
          (unwind-protect
               (progn
                 (btree-init node)
                 (dotimes (i 104)
                   (let ((value (mod i 26))
                         (block (mod (+ (floor i 26) (* i 7)) 13)))
                     (btree-insert node (key value) block (1+ i))
                     (when (<= (+ lo (ldb (byte 1 0) exclusive)) value (- hi (ldb (byte 1 1) exclusive)))
                       (push block tids))))
                 (let ((blocks (bounded-delete-index-blocks
                                node (make-btree-scan-bound :prefix (key lo) :inclusive-p (not (logbitp 0 exclusive)))
                                (make-btree-scan-bound :prefix (key hi) :inclusive-p (not (logbitp 1 exclusive))))))
                   (and (null *btree-read-leases*)
                        (equal blocks (if (> (length tids) +dml-page-batch-size+)
                                          :all
                                          (sort (remove-duplicates tids) #'<))))))
            (btree-forget node))))))

(rove:deftest delete-index-blocks-respect-a-bounded-probe
    (unit-check-property 'bounded-delete-blocks-follow-index-tids :profile :normal :seed 2108427 :expected-trials 40))

(rove:deftest scalar-dml-rejects-integer-nonmatches-before-row-decoding
    (dolist (type '(:int2 :int4 :int8))
      (dolist (suffix '(:int8 :text))
        (with-smgr-test-store
            (with-joined-dml-test-catalog
                (let* ((*wal-ready* nil)
                       (*current-snapshot* (make-snapshot-struct :xmin 44 :xmax 45 :curcid 1))
                       (table (gethash "dst" (database-tables database)))
                       (node (pg-class-relfilenode table))
                       (page (page-init))
                       (columns (pg-class-columns table))
                       (text-p (eq suffix :text))
                       (value (if text-p (make-string 127 :initial-element #\x) 302))
                       (matches nil)
                       (decode (symbol-function 'deform-heap-tuple))
                       (decoded 0))
                  (setf (pg-column-type (aref columns 0)) type
                        (pg-column-type (aref columns 1)) suffix
                        (pg-class-toast table) (and text-p (make-pg-toast)))
                  (smgr-create node)
                  (dotimes (id 24)
                    (heap-page-add-tuple page (form-heap-tuple (vector id value) columns +frozen-xid+ 0 0 0 0)
                                         0 nil))
                  (smgr-write node 0 page)
                  (let ((prepared (prepare-dml-subqueries
                                   (first (parse-statements "UPDATE dst SET id=0 WHERE id=7 RETURNING v")))))
                    (unwind-protect
                         (progn
                           (setf (symbol-function 'deform-heap-tuple)
                                 (lambda (&rest args) (incf decoded) (apply decode args)))
                           (stream-joined-dml-candidates
                            prepared table
                            (lambda (tuple source row modified-p)
                              (declare (ignore source modified-p))
                              (push (list (htup-offnum tuple) (aref row 0) (aref row 1)) matches))))
                      (setf (symbol-function 'deform-heap-tuple) decode)))
                  (rove:ok (equal matches (list (list 8 7 value))))
                  (rove:ok (= 1 decoded) (format nil "~s then ~s decoded ~d" type suffix decoded))))))))

(rove:deftest sparse-delete-reuses-pages-after-wal-spill
    (call-with-queued-clog-test
     (lambda ()
       (with-joined-dml-test-catalog
           (let* ((*wal-fpw-state* nil)
                  (*session-dml-scratch* (make-dml-scratch))
                  (*wal-transaction-buffers* (make-wal-transaction-buffers))
                  (*wal-dirty-resident-limit-pages* 0)
                  (*wal-dirty-page-recycle-pool* nil)
                  (*smgr-clean-limit-pages* 0)
                  (*current-snapshot* (make-snapshot-struct :xmin 44 :xmax 45 :curcid 1))
                  (table (gethash "dst" (database-tables database)))
                  (columns (pg-class-columns table))
                  (node (pg-class-relfilenode table))
                  (prepared (prepare-dml-subqueries
                             (first (parse-statements "DELETE FROM dst WHERE id % 3 = 0"))))
                  (validate (symbol-function 'validate-heap-page-claims))
                  (seen nil))
             (setf (backend-xid *backend*) 44)
             (smgr-create node)
             (dotimes (block 3)
               (let ((page (page-init)))
                 (loop for slot from 1 to 3
                       for row = (vector (+ block slot) block)
                       do (heap-page-add-tuple page (form-heap-tuple row columns +frozen-xid+ 0 0 0 0)
                                               block nil))
                 (smgr-write node block page)))
             (unwind-protect
                  (progn
                    (setf (symbol-function 'validate-heap-page-claims)
                          (lambda (&rest args)
                            (multiple-value-bind (items page) (apply validate args)
                              (push page seen)
                              (values items page))))
                    (rove:ok (= 3 (delete-dml-page-batches
                                   prepared table node 44
                                   (lambda (&rest args) (error "Unexpected scalar DELETE ~s" args)) 0 nil nil))))
               (setf (symbol-function 'validate-heap-page-claims) validate))
             (rove:ok (and (= 3 (length seen)) (first seen)
                           (eq (first seen) (second seen)) (eq (first seen) (third seen))))
             (rove:ok (null *wal-dirty-page-recycle-pool*))
             (rove:ok (eq (first seen) (wal-take-recycled-dirty-page (dml-scratch-pages *session-dml-scratch*))))
             ;; Each spilled image must retain its own deleted slot after reuse.
             (wal-commit-transaction 44 #'identity :source-id :test-source)
             (dotimes (block 3)
               (let ((page (smgr-read node block)))
                 (loop for slot from 1 to 3
                       for offset = (page-get-lp page slot)
                       do (rove:ok (= (if (zerop (mod (+ block slot) 3)) 44 0)
                                      (page-u32 page (+ offset +heap-tuple-xmax-off+))))))))))))

(rove:deftest sparse-update-reuses-spilled-source-pages
    (call-with-queued-clog-test
     (lambda ()
       (with-joined-dml-test-catalog
           (let* ((*wal-fpw-state* nil)
                  (*logical-capture-xid-modes* (make-hash-table))
                  (*session-dml-scratch* (make-dml-scratch))
                  (*wal-transaction-buffers* (make-wal-transaction-buffers))
                  (*wal-dirty-resident-limit-pages* 0)
                  (*wal-dirty-page-recycle-pool* nil)
                  (*smgr-clean-limit-pages* 0)
                  (*current-snapshot* (make-snapshot-struct :xmin 44 :xmax 45 :curcid 0))
                  (table (gethash "dst" (database-tables database)))
                  (columns (pg-class-columns table))
                  (node (pg-class-relfilenode table))
                  (prepared (prepare-dml-subqueries
                             (first (parse-statements "UPDATE dst SET v=99 WHERE id%2=0"))))
                  (validate (symbol-function 'validate-heap-page-claims))
                  (seen nil) (count nil))
             (setf (backend-xid *backend*) 44 (gethash 44 *logical-capture-xid-modes*) :skip)
             (smgr-create node)
             (dotimes (block 24)
               (let ((page (page-init)))
                 (heap-page-add-tuple page (form-heap-tuple (vector (* 2 block) block) columns +frozen-xid+ 0 0 0 0) block nil)
                 (smgr-write node block page)))
             (unwind-protect
                  (progn
                    (setf (symbol-function 'validate-heap-page-claims)
                          (lambda (&rest args)
                            (multiple-value-bind (items page) (apply validate args)
                              (push page seen)
                              (values items page))))
                    (setf count (call-with-maintenance-statement
                                 (lambda ()
                                   (stream-update-candidates prepared table node 44
                                                             (lambda (&rest args) (error "Unexpected scalar UPDATE ~s" args))
                                                             nil nil)))))
               (setf (symbol-function 'validate-heap-page-claims) validate))
             (wal-commit-transaction 44 #'identity :source-id :test-source)
             (rove:ok (= count 24))
             (rove:ok (null *wal-dirty-page-recycle-pool*))
             ;; Each group claims eight different pages before publishing any.
             ;; A source also receiving appended tuples can be revalidated.
             (rove:ok (and (>= (length seen) 24)
                           (<= 8 (length (remove-duplicates seen :test #'eq)) 10)))
             (rove:ok
              (loop for i below 24 for page = (smgr-read node i)
                    for offset = (page-get-lp page 1)
                    for target = (smgr-read node (page-u32 page (+ offset +heap-tuple-ctid-block-off+)))
                    for slot = (page-u16 page (+ offset +heap-tuple-ctid-offnum-off+))
                    always (and (= 44 (page-u32 page (+ offset +heap-tuple-xmax-off+)))
                                (with-live-page-item (target slot from size)
                                  (equalp (vector (* 2 i) 99)
                                          (deform-heap-tuple target columns :start from
                                                                            :limit (+ from size) :metadata :none)))))))))))

(rove:deftest heap-scan-polls-between-pages-and-at-eof-without-matches
    (with-smgr-test-store
        (let* ((*wal-ready* nil)
               (*backend* (make-backend :xid 44))
               (snapshot (make-snapshot-struct :xmin 44 :xmax 45 :curcid 1))
               (columns (vector (make-pg-column :attnum 1 :type :int4))))
          (smgr-create 9001)
          (dotimes (block 2)
            (let ((page (page-init)))
              (heap-page-add-tuple page (form-heap-tuple #(1) columns +frozen-xid+ 0 0 0 0) block nil)
              (smgr-write 9001 block page)))
          (dolist (blocks '(:all (0)))
            (let ((checked 0))
              (flet ((reject (page start limit infomask)
                       (declare (ignore page start limit infomask))
                       (incf checked)
                       (setf (backend-cancel-pending *backend*) t)
                       nil))
                (rove:ok (signals-sqlstate-p
                          "57014"
                          (heapam-scan 9001 columns snapshot
                                       (lambda (&rest args) (error "Unexpected match ~s" args))
                                       :raw-filter #'reject :tid-only-p t :blocks blocks)))
                (rove:ok (= 1 checked))
                (rove:ok (not (backend-cancel-pending *backend*)))))))))

(rove:deftest delete-requalifies-lossy-index-heap-pages
    (with-smgr-test-store
        (with-joined-dml-test-catalog
            (let* ((*wal-ready* nil)
                   (*current-snapshot* (make-snapshot-struct :xmin 44 :xmax 45 :curcid 1))
                   (table (gethash "dst" (database-tables database)))
                   (columns (pg-class-columns table))
                   (node (pg-class-relfilenode table))
                   (tree 9003)
                   (index (make-pg-index :name "dst_key" :oid tree :table-oid 9001 :relfilenode tree
                                         :columns '(1) :valid-p t))
                   (prepared (prepare-dml-subqueries
                              (first (parse-statements "DELETE FROM dst WHERE 4 <= id AND id < 8 AND v % 2 = 1"))))
                   (where (or (getf prepared :dml-row-where) (getf prepared :where)))
                   (*session-index-leaf-scratch* (list nil))
                   (leaf nil))
              (setf (gethash "dst_key" (database-indexes database)) index
                    (pg-class-indexes table) (list tree))
              (unwind-protect
                   (progn
                     (smgr-create node)
                     (btree-init tree)
                     (loop for ids in '((8 7 6 6) (1 2 3 9) (4 5 7 1))
                           for block from 0
                           for page = (page-init)
                           do (loop for id in ids for slot from 1
                                    for tuple = (form-heap-tuple (vector id slot) columns +frozen-xid+ 0 0 0 0)
                                    do (heap-page-add-tuple page tuple block nil)
                                       (btree-insert tree (encode-index-key (list id) '(:int4)) block slot))
                              (smgr-write node block page)
                              (visibilitymap-set-status node block +vm-all-visible-bit+))
                     (rove:ok (equal '(0 2) (delete-candidate-blocks table where)))
                     (setf leaf (car *session-index-leaf-scratch*))
                     (fill leaf 0)
                     (flet ((scan ()
                              (let ((seen nil))
                                (stream-joined-dml-candidates
                                 prepared table (lambda (&rest args) (error "Expected a TID, got ~s" args))
                                 nil nil t
                                 (lambda (block slot)
                                   (assert (null *btree-read-leases*))
                                   (push (cons block slot) seen)))
                                (nreverse seen))))
                       (let ((expected (scan))
                             (visit (symbol-function 'scan-heap-page-tids))
                             (visited nil)
                             (*wal-ready* t))
                         (rove:ok (equal '((0 . 3) (2 . 1) (2 . 3)) expected))
                         (setf (backend-xid *backend*) 44)
                         (flet ((record-block (page block callback filter snapshot all-visible-p)
                                  (when all-visible-p (push block visited))
                                  (funcall visit page block callback filter snapshot all-visible-p))
                                (acquire (registration)
                                  (sb-thread:with-mutex (*xid-lock*)
                                    (register-active-snapshot *current-snapshot* registration))))
                           (with-statement-snapshot (snapshot #'acquire)
                             (unwind-protect
                                  (progn
                                    (setf (symbol-function 'scan-heap-page-tids) #'record-block)
                                    (rove:ok (equal expected (scan))))
                               (setf (symbol-function 'scan-heap-page-tids) visit))))
                         (rove:ok (equal '(0 2) (nreverse visited)))))
                     (rove:ok (eq leaf (car *session-index-leaf-scratch*)))
                     (rove:ok (equalp leaf (smgr-read tree 1)))
                     (call-with-btree-relation-read-lock
                      tree (lambda () (rove:ok (eq :all (delete-candidate-blocks table where)))))
                     (setf (pg-index-predicate index) '(:bool t))
                     (rove:ok (eq :all (delete-candidate-blocks table where)))
                     (setf (pg-index-predicate index) nil (pg-index-valid-p index) nil)
                     (rove:ok (eq :all (delete-candidate-blocks table where))))
                (btree-forget tree))))))

(cl-spec:defproperty dml-prefix-matches-deformed-qualification
    ((x (range integer -32768 32767)) (y (range integer -32768 32767)))
  (:about prepare-dml-prefix-filter)
  (:trials (:normal 64))
  (flet ((matches (columns where rows)
           (let* ((evaluate (prepared-row-qualification where t))
                  (filter (prepare-dml-prefix-filter columns where
                                                     (lambda (row) (true-p (funcall evaluate row))))))
             (and filter
                  (loop for row in rows
                        for tuple = (form-heap-tuple row (subseq columns 0 (length row)) 3 0 0 0 1)
                        for page = (replace (make-page) tuple :start1 144)
                        always (eq (funcall filter page 144 (+ 144 (length tuple))
                                            (page-u16 page (+ 144 +heap-tuple-infomask-off+)))
                                   (true-p (eval-expr where (deform-heap-tuple tuple columns)))))))))
    (loop for type in '(:int2 :int4 :int8)
          for columns = (vector (make-pg-column :attnum 1 :type type)
                                (make-pg-column :attnum 2 :type type :missing-value 3)
                                (make-pg-column :attnum 3 :type :text))
          for left = (list :col 1 :type type)
          for where = (list :binop "<" left (list :col 2 :type type) :type :bool)
          for rows = (list (vector x y "payload") (vector x +null+ "tail")
                           (vector x) (vector +null+ y "tail") (vector y x "é"))
          always (and (matches columns where rows)
                      (matches (subseq columns 0 2) where
                               (mapcar (lambda (row) (subseq row 0 (min 2 (length row)))) rows))
                      (loop with divisor = (list :const (1+ (mod y 32767)) :type type)
                            with remainder = (list :binop "%" left divisor :type type)
                            with literal = (list :const (rem x (second divisor)) :type type)
                            with inputs = (list (vector x) (vector +null+) (vector y) #(0))
                            for operator in '("=" "<>" "<" "<=" ">" ">=")
                            always (and (matches (subseq columns 0 1)
                                                 (list :binop operator remainder literal :type :bool) inputs)
                                        (matches (subseq columns 0 1)
                                                 (list :binop operator literal remainder :type :bool) inputs)
                                        (matches columns
                                                 (list :binop operator literal (list :col 2 :type type) :type :bool)
                                                 rows)
                                        (loop for index in '(1 2)
                                              always (matches
                                                      columns
                                                      (list :and (list :binop "<=" left literal :type :bool)
                                                            (list :binop operator literal
                                                                  (list :binop "%" (list :col index :type type)
                                                                        divisor :type type) :type :bool)
                                                            :type :bool)
                                                      rows))))))))

(rove:deftest dml-page-remainder-handles-signed-extremes-and-widening
    (loop for type in '(:int2 :int4 :int8)
          for bits in '(16 32 64)
          for minimum = (- (ash 1 (1- bits)))
          for maximum = (lognot minimum)
          for columns = (vector (make-pg-column :attnum 1 :type :int2)
                                (make-pg-column :attnum 2 :type type))
          for where = `(:binop ">" (:const 0 :type :int4)
                               (:binop "%" (:cast (:col 2 :type ,type) :type :int8)
                                       (:const ,maximum :type :int8) :type :int8) :type :bool)
          for filter = (prepare-dml-prefix-filter
                        columns where (lambda (row) (declare (ignore row))
                                        (error "canonical input fell back to row evaluation")))
          do (dolist (value (list minimum -1 0 1 maximum))
               (let ((tuple (form-heap-tuple (vector 42 value) columns 3 0 0 0 1)))
                 (rove:ok (eq (minusp value)
                              (funcall filter tuple 0 (length tuple)
                                       (page-u16 tuple +heap-tuple-infomask-off+))))))))

(rove:deftest dml-prefix-qualification-reuses-only-fixed-inputs
    (unit-check-property 'dml-prefix-matches-deformed-qualification)
  (let ((columns (vector (make-pg-column :attnum 1 :type :text)
                         (make-pg-column :attnum 2 :type :int4)
                         (make-pg-column :attnum 3 :type :text))))
    (rove:ng (prepare-dml-prefix-filter columns
                                        '(:binop ">" (:col 2 :type :int4) (:const 0 :type :int4))
                                        #'identity))))

(rove:deftest raw-heap-equality-retains-signed-and-inline-text-matches
    (dolist (case (list (list :int2 -101 -100)
                        (list :int4 -101 -100)
                        (list :int8 -101 -100)
                        (list :float4 -2.25f0 -2.5f0)
                        (list :float8 -2.25d0 -2.5d0)
                        (list :numeric (make-sql-decimal 12500 4) (make-sql-decimal -12500 4))
                        (list :interval (make-sql-interval -1 0 1125000)
                              (make-sql-interval -1 0 1125001))
                        (list :timetz (make-sql-timetz 10000000 -60)
                              (make-sql-timetz 70000000 -120))
                        (list :uuid (sql-uuid-input "adefa715-f641-4862-9bb0-041ac8dcfd51")
                              (sql-uuid-input "adefa715-f641-4862-9bb0-041ac8dcfd50"))
                        (list :varchar (make-string 127 :initial-element #\a)
                              (concatenate 'string (make-string 126 :initial-element #\a) "b"))
                        (list :varchar "café" "cafe")))
      (destructuring-bind (type wanted other) case
        (let* ((columns (vector (make-pg-column :name "id" :type type :attnum 1)))
               (table (make-pg-class :columns columns))
               (expression (list :binop "=" (list :col 1 :type type)
                                 (list :const wanted :type type)))
               (filter (prepared-single-column-heap-filter table expression)))
          (rove:ok (functionp filter))
          (dolist (value (if (eq type :interval)
                             (list wanted other +null+ (make-sql-interval 0 -30 1125000))
                             (list wanted other +null+)))
            (let ((tuple (form-heap-tuple (vector value) columns 3 0 0 0 1)))
              (rove:ok (eq (not (null (funcall filter tuple 0 (length tuple)
                                               (page-u16 tuple +heap-tuple-infomask-off+))))
                           (true-p (eval-expr expression (vector value)))))))))))
