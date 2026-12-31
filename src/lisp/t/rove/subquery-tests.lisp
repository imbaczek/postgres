;;;; subquery-tests.lisp -- query boundaries and expression subplans.
(in-package #:pg)

(cl-spec:defproperty derived-source-positional-aliases
    ((width (range integer 1 32)) (count (range integer 0 34)) (ordinality boolean))
  (:about derived-source-targets make-query-target-table)
  (:trials (:normal 160))
  (let* ((names (loop for i below width collect (format nil "c~d" i)))
         (targets (loop for name in names collect (list :name name :type :int4 :typmod -1)))
         (aliases (loop for i below count collect (format nil "a~d" i)))
         (all (if ordinality (append names (list "ordinality")) names)))
    (flet ((rename-targets () (derived-source-targets targets aliases "s" ordinality)))
      (and (if (> count (length all))
               (signals-sqlstate-p "42P10" (rename-targets))
               (let* ((source (rename-targets))
                      (columns (pg-class-columns (make-query-target-table source "s"))))
                 (and (= (length columns) (length all))
                      (loop for column across columns for slot from 1
                            for name in (append aliases (nthcdr count all))
                            always (and (equal name (pg-column-name column))
                                        (eql slot (pg-column-attnum column))
                                        (eq (if (> slot width) :int8 :int4) (pg-column-type column)))))))
           (equal names (mapcar (lambda (target) (getf target :name)) targets))))))

(rove:deftest derived-source-names-and-view-origins
    (unit-check-property 'derived-source-positional-aliases)
  (let* ((query (first (parse-statements "SELECT 12 AS original")))
         (column (make-pg-column :attnum 1 :name "exposed" :type :int4 :typmod -1))
         (view (make-pg-class :oid 301 :name "v" :columns (vector column)
                              :view-definition (make-pg-view-definition :query query)))
         (source (with-catalog-read-lock (prepare-view-select-source view "v" "alias" 4)))
         (origin (first (getf source :origins))))
    (rove:ok (eq (getf source :table) view))
    (rove:ok (eq (getf source :columns) (pg-class-columns view)))
    (rove:ok (equal (getf source :alias) "alias"))
    (rove:ok (= (getf source :offset) 4))
    (rove:ok (equal "original" (getf (first (getf (getf source :subquery-prepared) :targets)) :name)))
    (rove:ok (and (eql (getf origin :table-oid) 301) (eql (getf origin :attnum) 1)))
    (let ((*expanding-view-oids* '(301)))
      (rove:ok (signals-sqlstate-p "42P17" (prepare-view-select-source view "v" nil 0))))))

(rove:deftest scope-rewrites-keep-literals-and-call-metadata-opaque
    (let* ((reference (list :outer-ref 2 '(:col 0 :type :int4) :type :int4 :typmod -1))
           (payload (list reference))
           (literal (list :const payload :type :record))
           (call (list :func "test" (list reference literal) :saved payload))
           (prepared (list :where call :order nil))
           (rebased (rebase-aggregate-input call 1)))
      (rove:ok (= 1 (second (first (third rebased)))))
      (rove:ok (eq payload (second (second (third rebased)))))
      (rove:ok (eq payload (getf (cdddr rebased) :saved)))
      (map-prepared-query-expressions
       (lambda (node depth)
         (declare (ignore depth))
         (if (eq (first node) :outer-ref) :rewritten node))
       prepared)
      (let ((result (getf prepared :where)))
        (rove:ok (eq :rewritten (first (third result))))
        (rove:ok (eq payload (second (second (third result)))))
        (rove:ok (eq payload (getf (cdddr result) :saved))))))

(rove:deftest outer-depths-follow-executable-references-and-referenced-ctes
    (let* ((hidden '(:outer-ref 9 (:col 0 :type :int4)))
           (local '(:outer-ref 1 (:col 0 :type :int4)))
           (test '(:outer-ref 2 (:col 0 :type :int4)))
           (nested '(:outer-ref 4 (:col 0 :type :int4)))
           (cte (make-sql-cte :prepared (list :where '(:outer-ref 5 (:col 0 :type :int4)))))
           (unused (make-sql-cte :prepared (list :where hidden)))
           (subplan (make-sql-subplan :test test :prepared (list :where nested)))
           (form (list :func "test" (list local (list :subplan subplan)
                                          (list :const hidden :type :record))
                       :saved hidden))
           (prepared (list :where form :ctes (list cte unused)
                           :relations (list (list :cte cte :cte-levelsup 0)))))
      (rove:ok (equal '(1 2 3 4) (prepared-query-outer-depths prepared)))))

(rove:deftest grouped-sublink-in-rewrites-shared-outer-reference
    (rove:ok (equalp '((3 t))
                     (subquery-test-rows
                      "SELECT d.x, (SELECT d.x IN (3,4)) FROM (SELECT 2 AS pad, 3 AS x) d GROUP BY d.x"))))

(rove:deftest aggregate-rebase-shifts-shared-subplan-once
    (let* ((column '(:col 1 :type :int4))
           (child (list :where (list :outer-ref 4 column)))
           (descriptor (make-sql-subplan :test (list :outer-ref 3 column)
                                         :prepared child))
           (subplan (list :subplan descriptor))
           (form (list :in subplan (list subplan) nil :type :bool
                       :comparisons (list (list subplan subplan))))
           (rebased (rebase-aggregate-input form 1)))
      (rove:ok (= 2 (second (sql-subplan-test descriptor))))
      (rove:ok (= 3 (second (getf child :where))))
      (rove:ok (eq descriptor (second (second rebased))))
      (rove:ok (eq subplan (caar (getf (cddddr rebased) :comparisons))))))

(rove:deftest analyzed-in-visits-typed-operands-and-keeps-metadata-opaque
    (let* ((reference '(:col 7 :type :int4))
           (metadata '(:col 99 :type :int4))
           (source (list :in '(:const 1) '((:const 2)) nil :type :bool
                         :comparisons (list (list reference '(:const 2)))
                         :saved metadata))
           (mapped (map-local-expression-operands
                    (lambda (form) (if (eq form reference) :mapped form))
                    source)))
      (rove:ok (expression-contains-column-p source))
      (rove:ok (not (some-local-plan-expression
                     (lambda (form walk) (declare (ignore walk)) (eq form metadata))
                     source)))
      (rove:ok (eq :mapped (caar (getf (cddddr mapped) :comparisons))))
      (rove:ok (eq reference (caar (getf (cddddr source) :comparisons))))
      (rove:ok (eq metadata (getf (cddddr mapped) :saved)))))

(rove:deftest scalar-operator-walks-keep-metadata-opaque
    (let ((operand (list :col 1 :type :int4))
          (metadata (list :col 99 :type :int4)))
      (dolist (expression (list (list :cast operand :type :int8 :saved metadata)
                                (list :binop "+" '(:const 1) operand :type :int4 :saved metadata)
                                (list :any "=" operand '(:const #(1)) :type :bool :saved metadata)
                                (list :and operand '(:bool t) :type :bool :saved metadata)))
        (flet ((has-node-p (target)
                 (some-local-plan-expression
                  (lambda (form walk) (declare (ignore walk)) (eq form target))
                  expression)))
          (rove:ok (has-node-p operand))
          (rove:ok (not (has-node-p metadata))))
        (let ((mapped (map-local-expression-operands
                       (lambda (form) (if (member form (list operand metadata) :test #'eq) :mapped form))
                       expression)))
          (rove:ok (member :mapped mapped))
          (rove:ok (eq (car (last mapped)) metadata))
          (rove:ok (member operand expression :test #'eq))))))

(rove:deftest array-access-walks-keep-bounds-and-metadata-distinct
    (let ((base (list :col 1 :type :int4-array))
          (lower (list :col 2 :type :int4))
          (upper (list :col 3 :type :int4))
          (source (list :col 4 :type :int4-array))
          (metadata (list :col 99 :type :int4)))
      (dolist (expression (list (list :array-subscript base (list lower upper) :saved metadata)
                                (list :array-slice base (list (list nil upper) (list lower nil)) :saved metadata)
                                (list :array-slice-assign base (list (list nil upper) (list lower nil))
                                      source :saved metadata)))
        (flet ((has-node-p (target)
                 (some-local-plan-expression
                  (lambda (form walk) (declare (ignore walk)) (eq form target))
                  expression)))
          (rove:ok (every #'has-node-p (list base lower upper)))
          (rove:ok (not (has-node-p metadata)))
          (when (eq (first expression) :array-slice-assign)
            (rove:ok (has-node-p source))))
        (let ((mapped (map-local-expression-operands
                       (lambda (form) (if (eq form metadata) :unexpected (list :mapped form)))
                       expression)))
          (rove:ok (equal (second mapped) (list :mapped base)))
          (rove:ok (equal (third mapped) (list :mapped (third expression))))
          (when (eq (first expression) :array-slice-assign)
            (rove:ok (equal (fourth mapped) (list :mapped source))))
          (rove:ok (eq (car (last mapped)) metadata))))))

(rove:deftest lateral-legality-inspects-unused-cte-without-rewriting
    (let* ((predicate (list :bool t))
           (outer (list :outer-ref 2 '(:col 1 :type :int4)))
           (child-order (list (cons outer :asc)))
           (child (list :order child-order))
           (definition (make-sql-cte :prepared child))
           (prepared (list :where predicate :ctes (list definition))))
      (rove:ok (prepared-query-lateral-reference-p prepared))
      (rove:ok (eq predicate (getf prepared :where)))
      (rove:ok (eq child-order (getf child :order)))
      (setf (second outer) 1)
      (rove:ok (not (prepared-query-lateral-reference-p prepared)))))

(rove:deftest prepared-subplan-discovery-preserves-expression-storage
    (let* ((hidden (list :subplan (make-sql-subplan :kind :scalar)))
           (outer (list :outer-ref 1 hidden))
           (where (list :bool t))
           (targets (list (list :expr outer)))
           (order (list (cons where :asc)))
           (prepared (list :where where :targets targets :order order :sublinks (list (second hidden)))))
      (rove:ok (eq prepared (plan-expression-subqueries prepared)))
      (rove:ok (null (getf prepared :sublinks)))
      (rove:ok (eq where (getf prepared :where)))
      (rove:ok (eq outer (getf (first targets) :expr)))
      (rove:ok (eq order (getf prepared :order)))))

(rove:deftest physical-plan-discovers-only-executable-subplans
    (let* ((nested (make-sql-subplan :kind :scalar))
           (hidden (make-sql-subplan :kind :scalar))
           (visible (make-sql-subplan :kind :any :test (list :subplan nested)))
           (expression (list :func "f"
                             (list (list :const (list :subplan hidden))
                                   (list :subplan visible)
                                   (list :subplan visible))
                             :saved (list :subplan hidden)))
           (plan (%make-query-plan :physical (list :project (list (list :expr expression)) nil))))
      (rove:ok (equal (query-plan-expression-subplans plan) (list visible nested)))))

(rove:deftest local-expression-mapper-leaves-scope-transitions-to-callers
    (let* ((column '(:col 2 :type :int4))
           (descriptor (make-sql-subplan :test column))
           (metadata '(:col 99 :type :int4))
           (subplan (list :subplan descriptor :saved metadata))
           (outer (list :outer-ref 1 column :type :int4)))
      (dolist (expression (list subplan outer))
        (rove:ok (equal expression
                        (map-local-expression-operands
                         (lambda (operand) (declare (ignore operand)) :unexpected)
                         expression)))
        (rove:ok (some-local-plan-expression
                  (lambda (operand walk) (declare (ignore walk)) (eq operand column))
                  expression)))
      (rove:ok (not (some-local-plan-expression
                     (lambda (operand walk) (declare (ignore walk)) (eq operand metadata))
                     subplan)))))

(rove:deftest project-set-visits-only-local-executable-operands
    (let* ((opaque '(:set-func "opaque" nil :type :text))
           (literal (list :const opaque :type :text))
           (set-call '(:set-func "local" nil :type :int4))
           (scalar (list :func "f" (list literal) :type :int4 :saved opaque))
           (call (list :func "f" (list literal set-call) :type :int4 :saved opaque))
           (subplan (list :subplan (make-sql-subplan :test set-call) :type :bool))
           (outer (list :outer-ref 1 set-call :type :int4)))
      (rove:ok (not (analyzed-expression-contains-set-p scalar)))
      (rove:ok (analyzed-expression-contains-set-p call))
      (rove:ok (not (analyzed-expression-contains-set-p subplan)))
      (rove:ok (not (analyzed-expression-contains-set-p outer)))
      (multiple-value-bind (targets order calls)
          (prepare-select-project-set (mapcar (lambda (expr) (list :expr expr)) (list call subplan outer))
                                      nil 2 nil)
        (rove:ok (null order))
        (rove:ok (equal calls (list set-call)))
        (let ((rewritten (getf (first targets) :expr)))
          (rove:ok (eq opaque (second (first (third rewritten)))))
          (rove:ok (equal (subseq (second (third rewritten)) 0 2) '(:col 3)))
          (rove:ok (eq opaque (getf (cdddr rewritten) :saved))))
        (rove:ok (eq subplan (getf (second targets) :expr)))
        (rove:ok (eq outer (getf (third targets) :expr))))))

(rove:deftest grouped-column-rewrites-visit-operands-and-preserve-metadata
    (let* ((literal '(:const (:col 99 :type :int4) :type :text))
           (column (aggregate-output-ref 2 :int4))
           (metadata '(:col 99 :type :int4))
           (call (list :func "f" (list column literal) :type :int4 :metadata metadata))
           (rewritten (rewrite-aggregate-columns call (list column))))
      (rove:ok (equal (third rewritten)
                      (list (aggregate-output-ref 1 :int4) literal)))
      (rove:ok (eq (getf (cdddr rewritten) :metadata) metadata))
      (let* ((*select-aggregate-analysis* (list :group-keys nil))
             (metadata '(:col 99 :type :int4 :aggregate-output t))
             (literal (list :const metadata :type :text))
             (descriptor '(:kind :sum :input (:col 2 :type :int4)))
             (aggregate (append (aggregate-output-ref 1 :int4) (list :aggregate-output t)))
             (signature
               (aggregate-expression-signature
                (list :func "f" (list aggregate literal) :type :int4 :metadata metadata)
                (vector descriptor))))
        (rove:ok (equal (third signature) (list '(:aggregate :sum (:col 2 :type :int4) nil nil nil) literal)))
        (rove:ok (eq (getf (cdddr signature) :metadata) metadata)))))

(rove:deftest aggregate-owner-ignores-opaque-local-columns
    (let* ((column '(:col 0 :type :int4))
           (outer (list :outer-ref 2 column))
           (nested (list :outer-ref 2 column))
           (order (list (cons (list :bool t) :asc)))
           (prepared (list :where nested :order order))
           (subplan (make-sql-subplan :test outer :prepared prepared))
           (literal (list :const (list column) :type :record))
           (call (list :func "test" (list outer literal) :saved (list column))))
      (rove:ok (= 2 (aggregate-input-owner-depth call)))
      (rove:ok (= 1 (aggregate-input-owner-depth (list :subplan subplan))))
      (rove:ok (eq order (getf prepared :order)))
      (rove:ok (zerop (aggregate-input-owner-depth (list :whole-row 0 (list outer)))))))

(rove:deftest aggregate-owner-tracks-nested-aggregate-depth
    (let* ((aggregate '(:col 1 :type :int8 :aggregate-output t))
           (outer (list :outer-ref 2 aggregate))
           (subplan (make-sql-subplan :prepared (list :where outer)))
           (subquery (list :subplan subplan))
           (local '(:col 2 :type :int4)))
      (rove:ok (equal '(1 1 nil nil nil) (multiple-value-list (aggregate-input-owner-depth subquery))))
      (rove:ok (equal '(0 1 0 nil nil)
                      (multiple-value-list
                       (aggregate-input-owner-depth (list :array (list local subquery))))))
      (rove:ok (equal '(0 0 nil nil nil) (multiple-value-list (aggregate-input-owner-depth aggregate))))))

(rove:deftest subquery-consumer-stop-crosses-limit
    (let* ((visited 0)
           (input (make-sql-iterator (lambda () (values (incf visited) t))))
           (limited (make-limit-sql-iterator 10 input)))
      (unwind-protect
           (rove:ok (eq :stop (map-sql-iterator limited (constantly :stop))))
        (close-sql-iterator limited))
      (rove:ok (= visited 1) "the consumer stops LIMIT before its own bound")))

(rove:deftest subquery-consumer-stop-crosses-append
    (let ((input (make-append-sql-iterator '((nil (:project nil (:result))) (nil (:unreachable))) nil)))
      (unwind-protect
           (rove:ok (eq :stop (map-sql-iterator input (constantly :stop)))
                    "consumer stop prevents opening the next arm")
        (close-sql-iterator input))))

(rove:deftest buffered-plan-clears-toast-demand-for-consumer
    (let ((original (symbol-function 'simple-select-toast-demand))
          (seen :unreached)
          (targets (list (list :expr '(:const 1 :type :int4 :typmod -1))))
          (order (list (cons '(:sort-output 1) nil))))
      (unwind-protect
           (progn
             ;; A synthetic demand isolates the outward-callback contract from storage.
             (setf (symbol-function 'simple-select-toast-demand)
                   (lambda (node relations) (declare (ignore node relations)) (list :sentinel)))
             (dolist (kind '(:sort :top-n))
               (setf seen :unreached)
               (let* ((project (list :project targets '(:result)))
                      (node (if (eq kind :sort) (list :sort order project)
                                (list :top-n order 1 project)))
                      (plan (%make-query-plan :physical node)))
                 (map-query-plan-rows plan nil
                                      (lambda (row)
                                        (declare (ignore row))
                                        (setf seen *select-toast-demand*)))
                 (rove:ok (null seen) (format nil "~a consumer sees no scan demand" kind)))))
        (setf (symbol-function 'simple-select-toast-demand) original))))

(rove:deftest bytea-substring-overloads
    (dolist (case '(("SELECT substr('\\x01020304'::bytea,2,2)::text" "\\x0203")
                    ("SELECT substring('\\x01020304'::bytea,3)::text" "\\x0304")
                    ("SELECT substr('\\x01020304'::bytea,0,2)::text" "\\x01")
                    ("SELECT substr('\\x01020304'::bytea,100,2)::text" "\\x")
                    ("SELECT substr('\\x01020304'::bytea,2,2147483647)::text" "\\x020304")
                    ("SELECT substr('\\x01020304'::bytea,2147483647,2147483647)::text" "\\x")))
      (rove:ok (equal (list (list (second case))) (subquery-test-rows (first case)))
               (first case)))
  (rove:ok (equal (list (list +null+)) (subquery-test-rows "SELECT substr(NULL::bytea,1,1)")))
  (dolist (case '(("SELECT substr('\\x01'::bytea,1,-1)" "22011")
                  ("SELECT substr(DISTINCT '\\x01'::bytea,'bad')" "42809")
                  ("SELECT substr('\\x01'::bytea,'bad' ORDER BY 1)" "42809")))
    (let ((error (handler-case (progn (subquery-test-rows (first case)) nil)
                   (pg-error (error) error))))
      (rove:ok (and error (string= (second case) (pg-error-sqlstate error))) (first case)))))

(rove:deftest bytea-concatenation
    (dolist (case '(("SELECT ('\\x0001'::bytea || '\\xff'::bytea)::text" "\\x0001ff")
                    ("SELECT ('\\x01'::bytea || '\\x0203')::text" "\\x010203")
                    ("SELECT ('\\x01' || '\\x0203'::bytea)::text" "\\x010203")
                    ("SELECT ('\\x'::bytea || '\\x00'::bytea)::text" "\\x00")
                    ("SELECT 'x' || 'y'" "xy")
                    ("SELECT ('x'::bytea || 'y'::text)" "\\x78y")
                    ("SELECT ('y'::text || 'x'::bytea)" "y\\x78")))
      (rove:ok (equal (list (list (second case))) (subquery-test-rows (first case))) (first case)))
  (dolist (sql '("SELECT NULL || '\\x01'::bytea" "SELECT '\\x01'::bytea || NULL"))
    (rove:ok (equal (list (list +null+)) (subquery-test-rows sql)) sql))
  (rove:ok (= (sql-bytea-concat-size 1 1073741818) 1073741819))
  (let ((condition (handler-case (progn (sql-bytea-concat-size 1 1073741819) nil)
                     (pg-error (error) error))))
    (rove:ok (and condition (string= (pg-error-sqlstate condition) "XX000")
                  (string= (pg-error-message condition) "invalid memory alloc request size 1073741824"))))
  (dolist (case '(("SELECT '\\x01'::bytea || ARRAY[1]" "42883")
                  ("SELECT ARRAY[1] || '\\x01'::bytea" "42883")
                  ("SELECT '\\x01'::bytea || 1" "42883")
                  ("SELECT '\\x01'::bytea || '\\x0'" "22023")))
    (let ((condition (handler-case (progn (subquery-test-rows (first case)) nil)
                       (pg-error (error) error))))
      (rove:ok (and condition (string= (pg-error-sqlstate condition) (second case))) (first case)))))

(rove:deftest native-length-of-concatenation
    (let ((text-concat (symbol-function 'sql-text-concat))
          (bytea-concat (symbol-function 'sql-bytea-concat)))
      (flet ((unexpected-concat (left right)
               (declare (ignore left right))
               (error "Length evaluation materialized the concatenation")))
        (unwind-protect
             (progn
               (setf (symbol-function 'sql-text-concat) #'unexpected-concat
                     (symbol-function 'sql-bytea-concat) #'unexpected-concat)
               (rove:ok (equal '((3 9))
                               (subquery-test-rows
                                "SELECT length(lhs || rhs), octet_length(lhs || rhs)
                                 FROM (VALUES ('é猫'::varchar(127), '𝄞'::text)) t(lhs, rhs)")))
               (rove:ok (equal '((3 3))
                               (subquery-test-rows
                                "SELECT length(lhs || rhs), octet_length(lhs || rhs)
                                 FROM (VALUES ('\\x00ff'::bytea, '\\xab'::bytea)) t(lhs, rhs)"))))
          (setf (symbol-function 'sql-text-concat) text-concat
                (symbol-function 'sql-bytea-concat) bytea-concat))))
  (rove:ok (equal (list (list +null+ +null+))
                  (subquery-test-rows
                   "SELECT length(lhs || rhs), octet_length(rhs || lhs)
                      FROM (VALUES (NULL::text, '𝄞'::text)) t(lhs, rhs)")))
  (let ((condition
          (handler-case
              (progn
                (subquery-test-rows
                 "SELECT length(lhs || (1 / n)::text)
                    FROM (VALUES (NULL::text, 0)) t(lhs, n)")
                nil)
            (pg-error (error) error))))
    (rove:ok (and condition (string= "22012" (pg-error-sqlstate condition))))))

(rove:deftest subquery-parser-forms
    (dolist (sql '("SELECT (SELECT 1)" "SELECT ((SELECT 1))"
                   "SELECT ((SELECT 1) UNION ALL SELECT 2)"
                   "SELECT EXISTS (SELECT 1)" "SELECT NOT EXISTS (SELECT 1)"
                   "SELECT 1 IN (SELECT 1)" "SELECT 1 NOT IN ((SELECT 1))"
                   "SELECT 1 = ANY (SELECT 1)" "SELECT 1 = SOME (SELECT 1)"
                   "SELECT 1 <> ALL (SELECT 1)" "SELECT ARRAY(SELECT 'x')"))
      (rove:ok (eq :select (getf (first (parse-statements sql)) :type)) sql)))

(rove:deftest subquery-parser-expression-continuations
    (dolist (sql '("SELECT 1 IN ((SELECT 1), 2)"
                   "SELECT 2 IN ((SELECT 1)+1)"
                   "SELECT 1 = ANY ((SELECT '{1}'::text[]))"))
      (rove:ok (first (parse-statements sql)) sql))
  (rove:ok (getf (prepare-select (first (parse-statements
                                         "SELECT sum(d.x) = ANY(SELECT 1) FROM (SELECT 1 AS x) d")))
                 :aggregate-p)))

(rove:deftest subquery-analysis-boundaries
    (dolist (sql '("SELECT (SELECT d.x) FROM (SELECT 1 AS x) d"
                   "SELECT (SELECT (SELECT d.x)) FROM (SELECT 1 AS x) d"
                   "SELECT (SELECT count(*) FROM (SELECT 1 AS x) d)"
                   "SELECT sum((SELECT sum(i.x) FROM (SELECT 1 AS x) i))"
                   "SELECT EXISTS(SELECT 1, 2)" "SELECT ARRAY(SELECT 'x')"))
      (let* ((prepared (prepare-select (first (parse-statements sql))))
             (target (first (getf prepared :targets))))
        (rove:ok target sql)))
  (let* ((prepared (prepare-select (first (parse-statements
                                           "SELECT (SELECT 'x' AS child_name)"))))
         (target (first (getf prepared :targets))))
    (rove:ok (string= (getf target :name) "child_name"))
    (rove:ok (eq (getf target :type) :text))
    (rove:ok (zerop (getf target :table-oid)))))

(rove:deftest subquery-analysis-frames-do-not-escape
    (let* ((prepared (prepare-select (first (parse-statements
                                             "SELECT sum((SELECT 1))"))))
           (descriptor (second (getf (first (getf prepared :aggregates)) :input)))
           (child (sql-subplan-prepared descriptor)))
      (rove:ok (null (select-scope-analysis-frame (getf prepared :scope))))
      (rove:ok (null (select-scope-analysis-frame (getf child :scope))))
      (rove:ok (null (select-scope-analysis-frame
                      (select-scope-parent (getf child :scope)))))))

(rove:deftest query-analysis-cleanup-follows-shared-scopes-and-back-edges
    (let* ((outer (make-select-scope :analysis-frame (list :kind :from)))
           (left (make-select-scope :parent outer :analysis-frame (list :kind :where)))
           (right (make-select-scope :parent outer :analysis-frame (list :kind :select)))
           (arm (list :scope left :source-relations nil))
           (root (list :set-operation :union :left arm :right (list :scope right))))
      ;; Exercise both kinds of back edge without relying on SQL parsing to
      ;; construct a cycle. The second arm must still be visited.
      (setf (getf arm :source-relations) (list (list :subquery-prepared root))
            (select-scope-parent outer) left)
      (clear-query-analysis-contexts root)
      (rove:ok (null (select-scope-analysis-frame outer)))
      (rove:ok (null (select-scope-analysis-frame left)))
      (rove:ok (null (select-scope-analysis-frame right)))))

(rove:deftest subquery-dml-analysis-frames-do-not-escape
    (let* ((*catalog* (make-catalog))
           (*backend* (make-backend :database "postgres"))
           (database (make-database :name "postgres" :oid 1))
           (table (make-pg-class
                   :oid 9000 :name "subquery_frame_test" :relfilenode 9000
                   :columns (vector (make-pg-column :name "id" :type :int8
                                                    :typmod -1 :attnum 1)))))
      (setf (gethash "postgres" (catalog-databases *catalog*)) database
            (gethash "subquery_frame_test" (database-tables database)) table)
      (let* ((prepared (prepare-dml-subqueries
                        (first (parse-statements
                                "INSERT INTO subquery_frame_test VALUES ((SELECT sum((SELECT 1))))"))))
             (descriptor (first (getf prepared :sublinks)))
             (child (sql-subplan-prepared descriptor))
             (nested (second (getf (first (getf child :aggregates)) :input))))
        (rove:ok (null (select-scope-analysis-frame (getf prepared :scope))))
        (rove:ok (null (select-scope-analysis-frame (getf child :scope))))
        (rove:ok (null (select-scope-analysis-frame
                        (getf (sql-subplan-prepared nested) :scope)))))))

(rove:deftest subquery-correlated-group-validation
    (let ((prepared (prepare-select (first (parse-statements
                                            "SELECT d.x, (SELECT d.x) FROM (SELECT 1 AS x) d GROUP BY d.x")))))
      (rove:ok (= (length (getf prepared :targets)) 2)))
  (rove:ok (signals-sqlstate-p "42803" (prepare-select (first (parse-statements
                                                               "SELECT count(*), (SELECT d.x) FROM (SELECT 1 AS x) d"))))))

(defun subquery-test-rows (sql)
  "Execute virtual-only query fixtures without storage or backend registration."
  (let* ((plan (plan-select-query (first (parse-statements sql))))
         (relations (getf (query-plan-prepared plan) :relations))
         (rows nil))
    (map-query-plan-rows plan relations
                         (lambda (row) (push (coerce (car row) 'list) rows)))
    (nreverse rows)))

(defun subquery-test-expected (value)
  (cond ((eq value :null) +null+)
        ((consp value) (cons (subquery-test-expected (car value))
                             (subquery-test-expected (cdr value))))
        ((and (vectorp value) (not (stringp value)))
         (map 'vector #'subquery-test-expected value))
        (t value)))

(defun checkpoint-test-facts (next oid)
  (let ((start +wal-segment-size+))
    (list :checkpoint start :checkpoint-timeline 2 :state-time 1700001000
          :snapshot (list :start start :redo start :timeline 2 :prev-timeline 1
                          :next-xid next :next-oid oid :time 1700000000
                          :oldest-active-xid (+ (ash (ldb (byte 32 32) next) 32) 3)))))

(cl-spec:defproperty checkpoint-record-preserves-persisted-counters
    ((epoch (range integer 0 4294967295)) (low (range integer 3 4294967295))
                                          (oid-high (range integer 0 4294967295)) (oid-low (range integer 0 4294967295)))
  (:about native-control-checkpoint-record)
  (:trials (:normal 100))
  (let* ((next (+ (ash epoch 32) low))
         (oid (+ (ash oid-high 32) oid-low))
         (*next-xid* 3)
         (*wal-insert-timeline* 17)
         (record (funcall 'native-control-checkpoint-record (checkpoint-test-facts next oid)))
         (values (sql-record-values record)))
    (and (= 20 (length values))
         (= 2 (aref values 3))
         (= 1 (aref values 4))
         (string= (format nil "~d:~d" epoch low) (aref values 7))
         (= oid (aref values 8))
         (string= (format nil "~d" oid) (value->text (aref values 8) :oid8))
         (= 3 (aref values 13))
         (= (* (- 1700000000 946684800) 1000000) (aref values 19))
         (every (lambda (index) (eq +null+ (aref values index)))
                '(5 6 9 10 11 12 14 15 16 17 18)))))

(rove:deftest checkpoint-record-analysis-is-nullary-typed-and-lazy
    (let ((original (symbol-function 'native-control-read))
          (reads 0))
      (unwind-protect
           (progn
             (setf (symbol-function 'native-control-read)
                   (lambda (directory) (declare (ignore directory)) (incf reads)
                           (checkpoint-test-facts (+ (ash 1 32) 9) 4294967301)))
             (let* ((plan (plan-select-query
                           (first (parse-statements "SELECT * FROM pg_catalog.pg_control_checkpoint()"))))
                    (targets (getf (query-plan-prepared plan) :targets)))
               (rove:ok (= 20 (length targets)))
               (rove:ok (= 6437 (type-oid (expr-type (getf (nth 8 targets) :expr)))))
               (rove:ok (zerop reads) "planning does not inspect control files"))
             (rove:ok (equal '((2 1 "1:9"))
                             (subquery-test-rows
                              "SELECT timeline_id,prev_timeline_id,next_xid FROM pg_control_checkpoint()")))
             (rove:ok (= 1 reads) "one scalar FROM row reads one control generation")
             (rove:ok (equal '(("\"4294967301\"" "\"3\""))
                             (subquery-test-rows
                              "SELECT to_json(next_oid),to_json(oldest_active_xid) FROM pg_control_checkpoint()"))))
        (setf (symbol-function 'native-control-read) original)))
  (dolist (sql '("SELECT pg_control_checkpoint(1)" "SELECT public.pg_control_checkpoint()"))
    (rove:ok (signals-sqlstate-p "42883" (plan-select-query (first (parse-statements sql))))
             sql)))

(rove:deftest checkpoint-record-counter-property-and-json
    (unit-check-property 'checkpoint-record-preserves-persisted-counters)
  (let* ((record (funcall 'native-control-checkpoint-record
                          (checkpoint-test-facts (+ (ash 1 32) 9) 18446744073709551615)))
         (json (sql-to-json record :record)))
    (rove:ok (search "\"next_oid\":\"18446744073709551615\"" json))
    (rove:ok (search "\"oldest_active_xid\":\"3\"" json)))
  (let ((record (funcall 'native-control-checkpoint-record
                         '(:checkpoint 0 :checkpoint-timeline 1))))
    (rove:ok (= 1 (aref (sql-record-values record) 3)))
    (rove:ok (eq +null+ (aref (sql-record-values record) 7))))
  (let* ((record (native-control-checkpoint-record
                  (checkpoint-test-facts +max-xid-one-past+ 0)))
         (values (sql-record-values record)))
    (rove:ok (string= "exhausted" (aref values 7)))
    (rove:ok (string= "000000020000000000000001" (aref values 2))
             "a segment-boundary REDO names its containing segment"))
  (let ((facts (checkpoint-test-facts 3 0)))
    (setf (getf (getf facts :snapshot) :timeline) #xffffffff
          (getf (getf facts :snapshot) :prev-timeline) #x80000000)
    (let ((values (sql-record-values (native-control-checkpoint-record facts))))
      (rove:ok (= -1 (aref values 3)))
      (rove:ok (= -2147483648 (aref values 4)))
      (rove:ok (string= "FFFFFFFF0000000000000001" (aref values 2))))))

(cl-spec:defproperty oid8-input-preserves-unsigned-width
    ((number (range integer 0 18446744073709551615)))
  (:about sql-oid8-input)
  (:trials (:normal 100))
  (and (= number (funcall 'sql-oid8-input (format nil "~d" number)))
       (= (mod (- number) (ash 1 64))
          (funcall 'sql-oid8-input (format nil "-~d" number)))))

(rove:deftest oid8-text-input-preserves-width-and-rejects-invalid-values
    (unit-check-property 'oid8-input-preserves-unsigned-width)
  (rove:ok (equal '((18446744073709551615 -1 4294967295 t))
                  (subquery-test-rows
                   "SELECT (-1::bigint)::oid8,('18446744073709551615'::oid8)::bigint,('4294967295'::oid)::oid8,'18446744073709551615'::oid8 > '9223372036854775807'::oid8")))
  (dolist (case '(("4294967296" 4294967296) ("-1" 18446744073709551615)
                  ("0xFFFFFFFFFFFFFFFF" 18446744073709551615) ("017" 15) ("0b101" 5)))
    (rove:ok (= (second case) (funcall 'sql-oid8-input (first case)))))
  (dolist (case '(("" "22P02") ("08" "22P02") ("1_0" "22P02") ("0x" "22P02")
                  ("18446744073709551616" "22003") ("-18446744073709551616" "22003")))
    (rove:ok (signals-sqlstate-p (second case) (funcall 'sql-oid8-input (first case))))))

(cl-spec:defproperty do-options-preserve-uncompiled-source
    ((value (range integer -10000 10000)) (language-first (member t nil)))
  (:about parse-statements)
  (:trials (:normal 100))
  (let* ((body (format nil "BEGIN PERFORM ~d; END;" value))
         (sql (if language-first
                  (format nil "DO LANGUAGE plpgsql $body$~a$body$" body)
                  (format nil "DO $body$~a$body$ LANGUAGE 'plpgsql'" body)))
         (ast (first (parse-statements sql)))
         (options (getf ast :options)))
    (and (eq (getf ast :type) :do)
         (string= body (cdr (assoc :source options)))
         (string= "plpgsql" (cdr (assoc :language options))))))

(rove:deftest do-options-retain-source-until-execution
    (unit-check-property 'do-options-preserve-uncompiled-source)
  (dolist (body '("BEGIN PERFORM 1; END;" "not valid plpgsql" ""))
    (let ((ast (first (parse-statements (format nil "DO $body$~a$body$" body)))))
      (rove:ok (eq :do (getf ast :type)))
      (rove:ok (equal (list (cons :source body)) (getf ast :options)))))
  (let ((ast (first (parse-statements "DO LANGUAGE plpgsql 'a' LANGUAGE sql 'b'"))))
    (rove:ok (equal '((:language . "plpgsql") (:source . "a")
                      (:language . "sql") (:source . "b"))
                    (getf ast :options))
             "C defers duplicate option validation to execution"))
  (dolist (sql '("DO" "DO LANGUAGE" "DO 1"))
    (rove:ok (signals-sqlstate-p "42601" (parse-statements sql))
             sql)))

(rove:deftest do-block-compiles-supported-statements-and-nesting
    (let* ((block (compile-do-source
                   "BEGIN SET LOCAL synchronous_commit = 'off'; BEGIN NULL; PERFORM * FROM pg_catalog.txid_current(); END; RESET application_name; END;"))
           (statements (getf block :statements))
           (nested (getf (second statements) :statements)))
      (rove:ok (equal '(:set :do-block :reset)
                      (mapcar (lambda (statement) (getf statement :type)) statements)))
      (rove:ok (getf (first statements) :local-p))
      (rove:ok (equal '(:do-null :perform)
                      (mapcar (lambda (statement) (getf statement :type)) nested)))
      (rove:ok (eq :select (getf (getf (second nested) :query) :type))))
  (rove:ok (null (getf (compile-do-source "BEGIN END") :statements)))
  (dolist (source '("BEGIN NULL END;" "BEGIN" "BEGIN END; NULL;" "BEGIN BEGIN END END"
                    "BEGIN IF ; THEN NULL; END IF; END;"))
    (rove:ok (signals-sqlstate-p "42601" (compile-do-source source))
             source))
  (let* ((block (compile-do-source "DECLARE n integer; BEGIN EXECUTE 'SELECT $1' INTO n USING 1; END;"))
         (statement (first (getf block :statements))))
    (rove:ok (eq :do-execute (getf statement :type)))
    (rove:ok (equal '("n") (getf statement :names)))
    (rove:ok (equal '((:const 1)) (getf statement :using))))
  (rove:ok (equal '((:type :do-commit :chain-p nil))
                  (getf (compile-do-source "BEGIN COMMIT; END;") :statements))))

(cl-spec:defproperty txid-current-preserves-full-xid-bits
    ((high (range integer 0 4294967295)) (low (range integer 3 4294967295)))
  (:about eval-func)
  (:trials (:normal 100))
  (let* ((xid (+ (ash high 32) low))
         (*backend* (make-backend :xid xid))
         (*physical-recovery-state* nil)
         (expected (if (>= xid (expt 2 63)) (- xid (expt 2 64)) xid)))
    (= expected (eval-func "txid_current" nil))))

(rove:deftest txid-current-analysis-does-not-allocate
    (let ((*backend* (make-backend)))
      (dolist (sql '("SELECT txid_current()" "SELECT * FROM pg_catalog.txid_current()"))
        (let* ((plan (plan-select-query (first (parse-statements sql))))
               (target (first (getf (query-plan-prepared plan) :targets))))
          (rove:ok (eq :int8 (expr-type (getf target :expr))) sql)
          (rove:ok (null (backend-xid *backend*)) "planning does not assign an XID")))
      (dolist (sql '("SELECT txid_current(1)" "SELECT public.txid_current()"))
        (rove:ok (signals-sqlstate-p "42883" (plan-select-query (first (parse-statements sql))))
                 sql))))

(rove:deftest txid-current-reuses-transaction-owner-and-full-width
    (unit-check-property 'txid-current-preserves-full-xid-bits)
  (dolist (xid (list 3 (+ (ash 1 32) 3) (1- (ash 1 63)) (+ (ash 1 63) 3)))
    (let* ((*backend* (make-backend :xid xid))
           (*physical-recovery-state* nil)
           (expected (if (logbitp 63 xid) (- xid (ash 1 64)) xid)))
      (rove:ok (equal (list (list expected expected))
                      (subquery-test-rows "SELECT txid_current(),txid_current()")))
      (rove:ok (equal (list (list expected expected))
                      (subquery-test-rows "SELECT f,f.f FROM txid_current() f")))
      (rove:ok (= xid (backend-xid *backend*))))))

(rove:deftest txid-current-allocates-on-first-execution-and-rejects-recovery
    (let ((original (symbol-function 'assign-xid))
          (allocations 0)
          (*physical-recovery-state* nil)
          (*backend* (make-backend)))
      (unwind-protect
           (progn
             (setf (symbol-function 'assign-xid)
                   (lambda (&optional owner)
                     (incf allocations)
                     (setf (backend-xid owner) (+ (ash 1 32) 3))))
             (let* ((plan (plan-select-query
                           (first (parse-statements "SELECT txid_current(),txid_current()"))))
                    (relations (getf (query-plan-prepared plan) :relations))
                    (rows nil))
               (rove:ok (zerop allocations))
               (map-query-plan-rows plan relations (lambda (row) (push (car row) rows)))
               (rove:ok (= allocations 1) "one allocation for repeated calls")
               (rove:ok (equalp rows (list (vector (+ (ash 1 32) 3) (+ (ash 1 32) 3))))))
             (setf (backend-xid *backend*) nil)
             (let ((*physical-recovery-state* :standby))
               (rove:ok
                (handler-case (progn (eval-func "txid_current" nil) nil)
                  (pg-error (condition)
                    (and (string= "55000" (pg-error-sqlstate condition))
                         (search "pg_current_xact_id()" (princ-to-string condition)))))))
             (rove:ok (= allocations 1) "recovery is rejected before allocation")
             (rove:ok (null (backend-xid *backend*))))
        (setf (symbol-function 'assign-xid) original))))

(cl-spec:defproperty scalar-function-from-preserves-value-and-column-alias
    ((value (range integer -10000 10000)) (alias-index (range integer 0 2)))
  (:about parse-from-relation expand-select-targets)
  (:trials (:normal 100))
  (let* ((suffix (nth alias-index '("" " AS f" " AS f(v)")))
         (name (nth alias-index '("abs" "f" "v")))
         (sql (format nil "SELECT * FROM abs(~d)~a" value suffix))
         (plan (plan-select-query (first (parse-statements sql)))))
    (and (equal (list name) (mapcar (lambda (target) (getf target :name))
                                    (getf (query-plan-prepared plan) :targets)))
         (equal (list (list (abs value))) (subquery-test-rows sql)))))

(rove:deftest scalar-functions-in-from-preserve-types-values-and-aliases
    (unit-check-property 'scalar-function-from-preserves-value-and-column-alias)
  (dolist (entry '(("SELECT * FROM length('abcd')" ((4)))
                   ("SELECT f FROM length('abcd') AS f" ((4)))
                   ("SELECT f.v FROM length('abcd') AS f(v)" ((4)))
                   ("SELECT * FROM length(NULL::text)" ((:null)))
                   ("SELECT * FROM pg_is_in_recovery()" ((nil)))
                   ("SELECT * FROM abs((SELECT row_number() OVER ())) f" ((1)))
                   ("SELECT d.x,f.v FROM (SELECT 'a' AS x UNION ALL SELECT 'abcd') d, length(d.x) f(v) ORDER BY f.v" (("a" 1) ("abcd" 4)))
                   ("SELECT * FROM abs((SELECT sum(d.x) FROM (SELECT -2 AS x UNION ALL SELECT -3) d)) AS f" ((5)))))
    (rove:ok (equalp (subquery-test-expected (second entry))
                     (subquery-test-rows (first entry))) (first entry))))

(rove:deftest scalar-function-from-keeps-query-level-aggregate-and-window-guards
    (dolist (entry '(("SELECT * FROM sum(1)" . "42803")
                     ("SELECT * FROM abs(sum(1))" . "42803")
                     ("SELECT * FROM abs(row_number() OVER ())" . "42P20")
                     ("SELECT * FROM no_such_scalar_function()" . "42883")
                     ("SELECT * FROM row_number() OVER ()" . "42601")
                     ("SELECT * FROM length('a') f(a,b)" . "42P10")
                     ("SELECT (length('a')).*" . "42809")
                     ("SELECT * FROM (SELECT 1 AS x) d RIGHT JOIN abs(d.x) f(v) ON true" . "42P10")
                     ("SELECT * FROM (SELECT 1 AS x) d FULL JOIN abs(d.x) f(v) ON true" . "42P10")))
      (rove:ok (equal (cdr entry)
                      (handler-case (progn (subquery-test-rows (car entry)) nil)
                        (pg-error (condition) (pg-error-sqlstate condition))))
               (car entry))))

(rove:deftest scalar-function-whole-row-reference-keeps-scalar-shape
    (dolist (entry '(("SELECT f.v,f FROM length('abc') AS f(v)" ((3 3)))
                     ("SELECT to_json(f)::text,to_json(f.*)::text FROM length('abc') AS f(v)" (("3" "3")))
                     ("SELECT to_json(d)::text FROM (SELECT * FROM length('abc') f(v)) d" (("{\"v\":3}")))
                     ("SELECT (SELECT f) FROM length('abc') f(v)" ((3)))
                     ("SELECT to_json(f)::text FROM (SELECT 0 AS n) d LEFT JOIN LATERAL length('abc') f(v) ON false" ((:null)))))
      (rove:ok (equalp (subquery-test-expected (second entry))
                       (subquery-test-rows (first entry))) (first entry))))

(rove:deftest scalar-function-from-retains-type-typmod-and-virtual-origin
    (dolist (entry '(("SELECT * FROM pg_catalog.int2abs(-2::smallint) f(v)" :int2 "v")
                     ("SELECT * FROM numeric_abs(1.20::numeric(8,2)) f(v)" :numeric "v")
                     ("SELECT * FROM length('abc') AS \"MiX\"" :int4 "MiX")))
      (let* ((plan (plan-select-query (first (parse-statements (first entry)))))
             (target (first (getf (query-plan-prepared plan) :targets))))
        (rove:ok (eq (second entry) (getf target :type)))
        (rove:ok (equal (third entry) (getf target :name)))
        (rove:ok (= -1 (getf target :typmod)))
        (rove:ok (zerop (getf target :table-oid)))
        (rove:ok (zerop (getf target :attnum))))))

(rove:deftest scalar-function-from-rejects-nested-set-results
    (dolist (sql '("SELECT * FROM to_json(pg_stat_get_activity(NULL))"
                   "SELECT * FROM json_build_array(pg_stat_get_wal_senders())"))
      (rove:ok
       (signals-sqlstate-p "0A000" (subquery-test-rows sql)) sql)))

(rove:deftest scalar-function-from-plan-reuses-parameter-bindings
    (let* ((*query-parameter-types* #(:int4))
           (*query-parameter-values* #(-3))
           (plan (plan-select-query
                  (first (parse-statements "SELECT f.v,f FROM abs($1) f(v)"))))
           (relations (getf (query-plan-prepared plan) :relations))
           (rows nil))
      (map-query-plan-rows plan relations (lambda (row) (push (coerce (car row) 'list) rows)))
      (setf *query-parameter-values* #(-8))
      (map-query-plan-rows plan relations (lambda (row) (push (coerce (car row) 'list) rows)))
      (rove:ok (equal '((3 3) (8 8)) (nreverse rows)))))

(rove:deftest subquery-execution-results
    (dolist (case '(("SELECT (SELECT 7)" ((7)))
                    ("SELECT (SELECT 7 WHERE false)" ((:null)))
                    ("SELECT EXISTS(SELECT 1 WHERE false), NOT EXISTS(SELECT 1)" ((nil nil)))
                    ("SELECT 1 IN (SELECT 1 UNION ALL SELECT 2)" ((t)))
                    ("SELECT 3 NOT IN (SELECT 1 UNION ALL SELECT NULL)" ((:null)))
                    ("SELECT NULL = ANY (SELECT 1 WHERE false), NULL = ALL (SELECT 1 WHERE false)" ((nil t)))
                    ("SELECT (SELECT d.x+1) FROM (SELECT 4 AS x UNION ALL SELECT 8) d" ((5) (9)))
                    ("SELECT (SELECT (SELECT d.x)) FROM (SELECT 4 AS x) d" ((4)))
                    ("SELECT (SELECT s.x FROM (SELECT d.x AS x) s) FROM (SELECT 4 AS x) d" ((4)))
                    ("SELECT (SELECT count(*) FROM (SELECT 1 AS x) q)" ((1)))
                    ("SELECT sum((SELECT sum(i.x) FROM (SELECT 1 AS x) i))" ((1)))
                    ("SELECT d.x, (SELECT d.x) FROM (SELECT 4 AS x) d GROUP BY d.x" ((4 4)))
                    ("SELECT ARRAY(SELECT 'x' UNION ALL SELECT NULL)::text" (("{x,NULL}")))))
      (let ((expected (subquery-test-expected (second case))))
        (rove:ok (equalp (subquery-test-rows (first case)) expected) (first case)))))

(rove:deftest subquery-scalar-cardinality
    (rove:ok
     (signals-sqlstate-p "21000" (subquery-test-rows "SELECT (SELECT 1 UNION ALL SELECT 2)"))))

(rove:deftest subquery-aggregate-owner
    (rove:ok (equal '((3)) (subquery-test-rows
                            "SELECT (SELECT sum(d.x)) FROM (SELECT 1 AS x UNION ALL SELECT 2) d")))
  (rove:ok (equal '((4)) (subquery-test-rows
                          "SELECT (SELECT sum(d.x)+1) FROM (SELECT 1 AS x UNION ALL SELECT 2) d")))
  (rove:ok (signals-sqlstate-p "42803" (subquery-test-rows
                                        "SELECT sum((SELECT sum(d.x))) FROM (SELECT 1 AS x) d")))
  (rove:ok (signals-sqlstate-p "21000" (subquery-test-rows
                                        "SELECT (SELECT sum(d.x) FROM (SELECT 1 UNION ALL SELECT 2) i) FROM (SELECT 1 AS x) d"))))

(rove:deftest subquery-distinct-grouped-output-order
    (rove:ok (equal '((1)) (subquery-test-rows "SELECT DISTINCT count(*) ORDER BY count(*)")))
  (rove:ok (equal '((1 1))
                  (subquery-test-rows
                   "SELECT DISTINCT d.y,count(*) FROM (SELECT 0 AS x,1 AS y) d GROUP BY d.y ORDER BY d.y")))
  (rove:ok (equal '((1 1))
                  (subquery-test-rows
                   "SELECT DISTINCT d.y,(SELECT d.y) AS correlated FROM (SELECT 0 AS x,1 AS y) d GROUP BY d.y ORDER BY correlated"))))

(rove:deftest subquery-distinct-repeated-expression
    (rove:ok (equal '((1))
                    (subquery-test-rows
                     "SELECT DISTINCT (SELECT d.x) FROM (SELECT 1 AS x) d ORDER BY (SELECT d.x)")))
  (rove:ok (equal '((2))
                  (subquery-test-rows
                   "SELECT DISTINCT (SELECT d.x)+1 FROM (SELECT 1 AS x) d ORDER BY (SELECT d.x)+1")))
  (rove:ok (equal '((1))
                  (subquery-test-rows
                   "SELECT DISTINCT (SELECT d.x) FROM (SELECT 1 AS x) d ORDER BY (SELECT x)")))
  (let* ((plan (plan-select-query
                (first (parse-statements
                        "SELECT DISTINCT (SELECT sum(o.x+nextval('unused'::text))) FROM (SELECT 1 AS x) o ORDER BY (SELECT sum(o.x+nextval('unused'::text)))")))))
    (rove:ok (= 1 (getf (query-plan-prepared plan) :aggregate-count))
             "ORDER reuses the selected outer-owned volatile transition")))

(rove:deftest subquery-semantic-nesting-and-final-dependencies
    (rove:ok (equal '((13))
                    (subquery-test-rows
                     "SELECT (SELECT sum(i.x + sum(o.x)) FROM (SELECT 10 AS x) i) FROM (SELECT 1 AS x UNION ALL SELECT 2) o")))
  (let* ((plan (plan-select-query
                (first (parse-statements
                        "SELECT (SELECT nextval('unused'::text) + CASE WHEN EXISTS(SELECT o.x) THEN 0 ELSE 0 END) FROM (SELECT 1 AS x) o"))))
         (descriptor (first (getf (query-plan-prepared plan) :sublinks))))
    (rove:ok (null (sql-subplan-depths descriptor))
             "EXISTS target removal precedes dependency classification")))

(cl-spec:defspec-function subquery-quantified-step
    (:args (kind (member :any :all))
           (accumulated (member nil t :sql-null))
           (value (member nil t :sql-null)))
  (:returns (member nil t :sql-null))
  (:post
   (eq result
       (if (eq kind :any)
           (cond ((or (eq accumulated t) (eq value t)) t)
                 ((or (eq accumulated +null+) (eq value +null+)) +null+)
                 (t nil))
           (cond ((or (null accumulated) (null value)) nil)
                 ((or (eq accumulated +null+) (eq value +null+)) +null+)
                 (t t))))))

(cl-spec:defproperty subquery-quantified-fold-truth
    ((digits (range integer 0 1048575))
     (size (range integer 0 12))
     (all-p boolean))
  (:about subquery-quantified-step)
  (:trials (:normal 300))
  (let* ((values (loop for index below size
                       collect (aref (vector nil t +null+) (mod (floor digits (expt 3 index)) 3))))
         (kind (if all-p :all :any))
         (actual (reduce (lambda (accumulated value)
                           (subquery-quantified-step kind accumulated value))
                         values :initial-value all-p))
         (expected (if all-p
                       (cond ((member nil values) nil)
                             ((member +null+ values) +null+)
                             (t t))
                       (cond ((member t values) t)
                             ((member +null+ values) +null+)
                             (t nil)))))
    (eq actual expected)))

(cl-spec:defproperty subquery-generated-scalar-cardinality
    ((size (range integer 0 6)) (value (range integer -1000 1000)))
  (:about eval-subquery-expression)
  (:trials (:normal 150))
  (let* ((child (if (zerop size) "SELECT 1 WHERE false"
                    (format nil "~{~a~^ UNION ALL ~}"
                            (loop repeat size collect (format nil "SELECT ~d" value)))))
         (sql (format nil "SELECT (~a)" child)))
    (handler-case
        (let ((rows (subquery-test-rows sql)))
          (and (<= size 1)
               (equal rows (list (list (if (zerop size) +null+ value))))))
      (pg-error (condition)
        (and (> size 1) (string= (pg-error-sqlstate condition) "21000"))))))

(rove:deftest subquery-generated-scalar-cardinality-check
    (unit-check-property 'subquery-generated-scalar-cardinality))

(rove:deftest subquery-generated-quantified-truth
    (let ((data (cl-spec:result-data
                 (cl-spec:check-function 'subquery-quantified-step :trials 300 :seed 42))))
      (rove:ok (eq (getf data :status) :passed) (format nil "~s" data)))
  (unit-check-property 'subquery-quantified-fold-truth))

(cl-spec:defproperty outer-integer-scan-tests-match-evaluation
    ((a (range integer -30000 30000)) (b (range integer -30000 30000))
                                      (i (range integer 0 5)) (j (range integer 0 2)) (reversed boolean))
  (:about make-scalar-column-comparison-filter)
  (:trials (:normal 150))
  (let* ((type (aref #(:int2 :int4 :int8) j))
         (column (list :col 1 :type type))
         (outer (list :outer-ref 1 column :type type))
         (bound (list :binop "+" outer (list :const 7 :type type) :type type))
         (operator (aref #("=" "<>" "<" "<=" ">" ">=") i))
         (term (list :binop operator (if reversed bound column) (if reversed column bound) :type :bool)))
    (loop for value in (list a b +null+)
          always (let ((*subquery-outer-frames* (list (make-subquery-parameter-frame (vector value)))))
                   (multiple-value-bind (test slot accept) (make-scalar-column-comparison-filter term t)
                     (and test (eql slot 0) accept
                          (loop for item in (list a (+ a 7) b (+ b 7) +null+)
                                for row = (vector item)
                                for expected = (true-p (eval-expr term row))
                                always (and (eql expected (funcall test row))
                                            (eql expected (funcall accept item))))))))))

(rove:deftest outer-integer-scan-bounds-are-lazy-and-frame-local
    (unit-check-property 'outer-integer-scan-tests-match-evaluation)
  (let* ((column '(:col 1 :type :int4))
         (outer (list :outer-ref 1 column :type :int4))
         (bound (list :binop "+" outer '(:const 1 :type :int4) :type :int4))
         (term (list :binop "=" column bound :type :bool))
         (*subquery-outer-frames* (list (make-subquery-parameter-frame #(2147483647)))))
    ;; Opening the scan must succeed. Both operands run for a visible NULL.
    (multiple-value-bind (test slot accept) (make-scalar-column-comparison-filter term t)
      (rove:ok (and test (eql slot 0) accept))
      ;; Fetching can resume outside the binding that opened the scan.
      (let ((*subquery-outer-frames* (list (make-subquery-parameter-frame #(41)))))
        (rove:ok (signals-sqlstate-p "22003" (funcall test (vector +null+))))
        (rove:ok (signals-sqlstate-p "22003" (funcall accept 42)))))
    (rove:ok (null (make-scalar-column-comparison-filter term)))
    (dolist (operand (list column (list :outer-ref 2 column :type :int4)
                           (list :func "volatile" nil :type :int4)))
      (let ((mixed (list :binop "+" outer operand :type :int4)))
        (rove:ok (null (make-scalar-column-comparison-filter
                        (list :binop "=" column mixed :type :bool) t)))))))

(rove:deftest subquery-value-and-cache-ownership
    (let* ((record (make-sql-record :fields '((:name "x" :type :text)) :values #("kept")))
           (copy (copy-query-datum record)))
      (rove:ok (equalp (sql-record-fields copy) (sql-record-fields record)))
      (rove:ok (equalp (sql-record-values copy) #("kept")))
      (rove:ok (not (eq (sql-record-values copy) (sql-record-values record)))))
  (let* ((*subquery-result-cache* (make-hash-table :test #'eq))
         (owner (make-hash-table :test #'eq))
         (*subquery-outer-frames* (list (cons #(7) owner)))
         (descriptor (make-sql-subplan :kind :scalar :depths '(2))))
    (rove:ok (eq owner (subquery-cache-for descriptor)))
    (setf (sql-subplan-depths descriptor) nil)
    (rove:ok (eq *subquery-result-cache* (subquery-cache-for descriptor)))
    (setf (sql-subplan-depths descriptor) '(1))
    (rove:ok (null (subquery-cache-for descriptor)))))

(rove:deftest subquery-explain-and-instrumentation
    (let* ((plan (plan-select-query
                  (first (parse-statements
                          "SELECT (SELECT d.x) FROM (SELECT 1 AS x UNION ALL SELECT 2 UNION ALL SELECT 3) d"))))
           (relations (getf (query-plan-prepared plan) :relations))
           (descriptor (first (getf (query-plan-prepared plan) :sublinks)))
           (child (sql-subplan-plan descriptor))
           (*query-plan-instrumentation-p* t))
      (map-query-plan-rows plan relations (lambda (row) (declare (ignore row))))
      (rove:ok (= 3 (plan-node-metadata-actual-loops
                     (gethash (query-plan-physical child) (query-plan-metadata child)))))
      (rove:ok (search "SubPlan" (format-query-plan plan relations t)))
      (map-query-plan-rows plan relations (lambda (row) (declare (ignore row))))
      (rove:ok (= 3 (plan-node-metadata-actual-loops
                     (gethash (query-plan-physical child) (query-plan-metadata child))))
               "a new execution resets, while rescans accumulate"))
  (let ((plan (plan-select-query (first (parse-statements "SELECT (SELECT 1)")))))
    (rove:ok (search "InitPlan" (format-query-plan plan)))))

(rove:deftest subquery-mixed-registration-is-atomic
    (let ((*relation-writers* (make-hash-table :test #'eql))
          (*relation-readers* (make-hash-table :test #'eql))
          (*relation-builders* (make-hash-table :test #'eql))
          (*relation-reader-blockers* (make-hash-table :test #'eql))
          (*relation-build-groups* (make-hash-table :test #'eq))
          (*backend* (make-backend :statement-deadline (1- (get-internal-real-time)))))
      (setf (gethash 20 *relation-reader-blockers*) :blocked)
      (rove:ok (signals-sqlstate-p "57014" (register-relation-accesses '(10) '(10 20) 42)))
      (rove:ok (zerop (hash-table-count *relation-writers*)) "blocked admission installs no writer")
      (rove:ok (zerop (hash-table-count *relation-readers*)) "blocked admission installs no reader")
      (remhash 20 *relation-reader-blockers*)
      (register-relation-accesses '(10) '(10 20) 42)
      (rove:ok (equal '(42) (gethash 10 *relation-writers*)))
      (rove:ok (equal '(42) (gethash 10 *relation-readers*))
               "overlapping access retains read ownership")
      (rove:ok (equal '(42) (gethash 20 *relation-readers*)))))

(rove:deftest subquery-version-key-detects-change
    (let ((tuple (make-htup :block 2 :offnum 3 :xmin 4 :xmax 0 :cid 1
                            :ctid-block 2 :ctid-offnum 3 :values #(8))))
      (let ((before (heap-tuple-version-key tuple)))
        (rove:ok (equal before (heap-tuple-version-key tuple)))
        (setf (htup-xmax tuple) 9)
        (rove:ok (equal before (heap-tuple-version-key tuple))
                 "an aborted writer's xmax does not change the target version")
        (setf (htup-offnum tuple) 4)
        (rove:ok (not (equal before (heap-tuple-version-key tuple)))))))
