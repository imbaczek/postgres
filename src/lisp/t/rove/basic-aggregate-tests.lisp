(in-package #:pg)

(cl-spec:defproperty speculative-order-output-count
    ((selected (range integer 1 5)) (ordered (range integer 1 6)) (grouped boolean))
  (:about analyze-order-expression call-with-expression-probe)
  (:trials (:normal 80))
  (flet ((expressions (n)
           (loop for i from 1 to n collect (format nil "sum(nextval('s~d'::text))" i))))
    (let* ((order (expressions ordered))
           (sql (format nil "SELECT ~{~a~^,~} FROM (SELECT 1 AS k) q ~:[~;GROUP BY k~] ORDER BY ~{~a~^,~}"
                        (expressions selected) grouped (append order (reverse order))))
           (plan (plan-select-query (first (parse-statements sql))))
           (prepared (query-plan-prepared plan)))
      ;; A repeated ORDER target reuses its selected or hidden expression.
      (and (= selected (length (getf prepared :targets)))
           (= (max selected ordered) (length (getf prepared :aggregates)))))))

(rove:deftest expression-probes-own-only-retained-outputs
    (unit-check-property 'speculative-order-output-count :expected-trials 80)
  (let* ((sql "WITH q AS (SELECT 'p'::text AS name)
               SELECT (pg_get_publication_tables((SELECT name FROM q))).*")
         (prepared (query-plan-prepared (plan-select-query (first (parse-statements sql))))))
    (rove:ok (= 4 (length (getf prepared :targets))
                (length (getf prepared :sublinks))
                (sql-cte-references (first (getf prepared :ctes)))))))

(rove:deftest failed-record-probes-preserve-pending-group-references
    (let* ((outputs (make-array 3 :fill-pointer 0 :adjustable t :initial-element nil))
           (*select-analysis-frame* (list :kind :select-target :descriptors outputs
                                          :group-layout-pending t :pending-aggregate-refs nil))
           (*select-aggregate-analysis* *select-analysis-frame*))
      (flet ((raw (sql)
               (getf (first (getf (first (parse-statements sql)) :targets)) :expr)))
        (let* ((expression (raw "SELECT sum(1)"))
               (selected (analyze-expr expression nil))
               (pending (getf *select-analysis-frame* :pending-aggregate-refs)))
          (rove:ok (eq selected (first pending)))
          ;; One rejected probe reuses a transition and the other appends one.
          (dolist (call (list expression (raw "SELECT sum(2)")))
            (rove:ok (signals-sqlstate-p "42809" (sql-composite-call-fields call nil)))
            (rove:ok (eq pending (getf *select-analysis-frame* :pending-aggregate-refs)))
            (rove:ok (= 1 (length outputs)))
            (rove:ok (null (aref outputs 1))))
          (install-aggregate-group-layout *select-analysis-frame* '(:key))
          (rove:ok (= 2 (second selected)))))))

(rove:deftest analyzed-casts-retain-input-collation
    (dolist (case '(("SELECT 'x'::name" 950 nil)
                    ("SELECT ('x'::name)::text" 950 nil)
                    ("SELECT ('x'::text)::name" 100 nil)
                    ("SELECT (('x'::name)::text COLLATE \"default\")::varchar" 100 t)
                    ("SELECT 1::integer" 0 nil)))
      (destructuring-bind (sql oid explicit-p) case
        (let* ((statement (first (parse-statements sql)))
               (raw (getf (first (getf statement :targets)) :expr)))
          (rove:ok (equal (list oid explicit-p)
                          (multiple-value-list (expr-collation (analyze-expr raw nil))))
                   sql)))))

(rove:deftest collation-for-reports-typed-and-unknown-inputs
    (dolist (case '(("SELECT COLLATION FOR ('x')" :null)
                    ("SELECT COLLATION FOR (NULL)" :null)
                    ("SELECT COLLATION FOR ((ROW(NULL::text COLLATE \"C\")).f1)" "\"C\"")
                    ("SELECT COLLATION FOR (btrim((ROW('x'::text COLLATE \"C\")).f1, 'y'::text COLLATE \"default\"))"
                     "\"default\"")
                    ("SELECT COLLATION FOR ('x'::name || 'y'::text)" "\"C\"")
                    ("SELECT COLLATION FOR (NULL::text[] || ARRAY['x' COLLATE \"C\"])" "\"C\"")
                    ("SELECT COLLATION FOR (nullif('x','x' COLLATE \"C\"))" "\"C\"")
                    ("SELECT COLLATION FOR (ARRAY[['x' COLLATE \"C\"],['y']])" "\"C\"")
                    ("SELECT COLLATION FOR ((ARRAY['x'::text] COLLATE \"C\")[8])" "\"C\"")
                    ("SELECT COLLATION FOR ((ARRAY['x'::text] COLLATE \"C\")[1:2])" "\"C\"")
                    ("SELECT COLLATION FOR (coalesce(NULL::text COLLATE \"C\", 'x'::text))" "\"C\"")
                    ("SELECT COLLATION FOR (CASE WHEN true THEN 'x'::text ELSE 'y'::name END)" "\"C\"")
                    ("SELECT COLLATION FOR (CASE 'a' COLLATE \"C\" WHEN 'a' THEN 'x'::text END)"
                     "\"default\"")
                    ("SELECT COLLATION FOR (greatest('x', 'y' COLLATE \"C\"))" "\"C\"")
                    ("SELECT COLLATION FOR (lower('X'::name))" "\"C\"")
                    ("SELECT COLLATION FOR (lower('X' COLLATE \"C\"))" "\"C\"")
                    ("SELECT COLLATION FOR (btrim('X'::name, 'X'::text COLLATE \"default\"))"
                     "\"default\"")
                    ("SELECT COLLATION FOR ('x' COLLATE \"C\")" "\"C\"")
                    ("SELECT COLLATION FOR (('x'::text COLLATE pg_catalog.\"C\")::varchar)" "\"C\"")
                    ("SELECT COLLATION FOR ('x' COLLATE \"default\")" "\"default\"")
                    ("SELECT COLLATION FOR (NULL::text)" "\"default\"")
                    ("SELECT COLLATION FOR (('x'::name)::text)" "\"C\"")
                    ("SELECT pg_catalog.pg_collation_for(('x'::text)::name)" "\"default\"")))
      (destructuring-bind (sql expected) case
        (let* ((statement (first (parse-statements sql)))
               (raw (getf (first (getf statement :targets)) :expr))
               (value (eval-expr (analyze-expr raw nil) nil)))
          (rove:ok (equal value (if (eq expected :null) +null+ expected)) sql)))))

(rove:deftest catalog-column-collation-survives-resolution
    (let* ((table (lookup-sql-system-relation "pg_proc"))
           (scope (make-base-select-scope "pg_proc" "p" table))
           (inner (make-select-scope :parent scope)))
      (dolist (name '("proname" "prosrc" "proargnames"))
        (let ((local (resolve-select-column scope "p" name))
              (outer (resolve-select-column inner "p" name)))
          (rove:ok (= (sql-type-collation-oid :name) (expr-collation local)))
          (rove:ok (= (expr-collation local) (expr-collation outer)))))))

(rove:deftest projected-column-collation-has-implicit-strength
    (dolist (sql '("SELECT v FROM (SELECT 'x'::text COLLATE \"C\" AS v) s"
                   "WITH s AS (SELECT 'x'::text COLLATE \"C\" AS v) SELECT v FROM s"
                   "SELECT v FROM unnest(ARRAY['x'::text] COLLATE \"C\") AS s(v)"
                   "SELECT v FROM (VALUES ('a'), ('b'), ('c' COLLATE \"C\"), ('d')) AS s(v)"
                   "SELECT v FROM (VALUES ('a' COLLATE \"C\")) AS s(v)"
                   "SELECT v FROM (SELECT 'a' AS v UNION ALL SELECT 'b' COLLATE \"C\") s"
                   "SELECT v FROM (SELECT min('a'::text COLLATE \"C\") AS v) s"
                   "SELECT v FROM (VALUES ('a' COLLATE \"C\")) s(v) GROUP BY v"
                   "SELECT v FROM (SELECT min('a'::text COLLATE \"C\") OVER () AS v) s"))
      (let* ((prepared (prepare-select (first (parse-statements sql))))
             (target (getf (first (getf prepared :targets)) :expr)))
        (rove:ok (equal (list (sql-type-collation-oid :name) nil)
                        (multiple-value-list (expr-collation target)))
                 sql))))

(rove:deftest project-set-slot-retains-call-collation
    (let* ((oid (sql-type-collation-oid :name))
           (call (list :set-func "collation_rows" nil :type :text :typmod -1
                                                      :collation-oid oid :explicit-collation-p t))
           (targets (prepare-select-project-set (list (list :expr call)) nil 0 nil))
           (slot (getf (first targets) :expr)))
      (rove:ok (eq :col (first slot)))
      (rove:ok (equal (list oid t) (multiple-value-list (expr-collation slot))))))

(rove:deftest plpgsql-variable-collation-is-implicit
    (let* ((variable (make-plpgsql-variable :name "local" :type :text :typmod -1 :value "x"))
           (oid (sql-type-collation-oid :name)))
      (let ((*sql-routine-input-collation* oid))
        (rove:ok (equal (list oid nil)
                        (multiple-value-list (expr-collation (plpgsql-variable-expression variable))))))
      (let ((*sql-routine-input-collation* nil))
        (rove:ok (= (sql-type-collation-oid :text)
                    (expr-collation (plpgsql-variable-expression variable)))))
      (let ((*sql-routine-input-collation* oid))
        (setf (plpgsql-variable-collation-oid variable) (sql-type-collation-oid :text))
        (rove:ok (equal (list (sql-type-collation-oid :text) nil)
                        (multiple-value-list
                         (expr-collation (plpgsql-variable-expression variable))))))))

(rove:deftest subquery-collation-has-implicit-strength
    (dolist (sql '("SELECT (SELECT 'x'::text COLLATE \"C\")"
                   "SELECT ARRAY(SELECT 'x'::text COLLATE \"C\")"))
      (let* ((prepared (prepare-select (first (parse-statements sql))))
             (target (getf (first (getf prepared :targets)) :expr)))
        (rove:ok (equal (list (sql-type-collation-oid :name) nil)
                        (multiple-value-list (expr-collation target)))
                 sql))))

(rove:deftest direct-string-aggregate-consumes-reused-input-and-preserves-nulls
    (let* ((comma '(:kind :string-agg :type :text
                    :input (:array ((:col 1 :type :text) (:const "," :type :text)))))
           (without-delimiter
               (list :kind :string-agg :type :text
                     :input (list :array (list '(:col 1 :type :text) (list :const +null+ :type :text)))))
           (descriptors (list comma without-delimiter))
           (*datum-origin-capture* nil))
      (rove:ok (direct-string-aggregate-bindings descriptors))
      (rove:ok (null (direct-string-aggregate-bindings
                      (list (append comma '(:aggregate-filter (:bool nil)))))))
      (flet ((run (values)
               (let* ((row (make-array 1))
                      (closed 0)
                      (input (make-sql-iterator
                              (lambda ()
                                (when values
                                  (setf (svref row 0) (pop values))
                                  (values row t)))
                              (lambda () (incf closed))))
                      (aggregate (make-sorted-aggregate-iterator input nil descriptors)))
                 (unwind-protect
                      (multiple-value-bind (result present) (sql-iterator-next aggregate)
                        (rove:ok present)
                        (rove:ok (not (nth-value 1 (sql-iterator-next aggregate))))
                        result)
                   (close-sql-iterator aggregate)
                   (rove:ok (= 1 closed))))))
        (rove:ok (equalp (run (list "" +null+ "é" "last")) #(",é,last" "élast")))
        (rove:ok (equalp (run nil) (vector +null+ +null+))))))

(rove:deftest sorted-aggregate-keeps-origins-for-ordinary-min
    (let* ((origin (make-datum-origin :compressed (make-heap-compressed-varlena :payload #(1 2))))
           (count-descriptor '(:kind :count :type :int8))
           (min-descriptor '(:kind :min :input (:col 1 :type :text) :type :text)))
      (dolist (*datum-origin-capture* '(nil t))
        (dolist (include-min-p '(nil t))
          (let* ((pending t)
                 (input (make-sql-iterator
                         (lambda ()
                           (when pending
                             (setf pending nil)
                             (values (vector "first") t (vector origin))))))
                 (descriptors (if include-min-p (list count-descriptor min-descriptor)
                                  (list count-descriptor)))
                 (iterator (let ((*datum-origin-capture* (not *datum-origin-capture*)))
                             (make-sorted-aggregate-iterator input nil descriptors))))
            (unwind-protect
                 (multiple-value-bind (row present origins) (sql-iterator-next iterator)
                   (rove:ok present)
                   (rove:ok (equalp row (if include-min-p (vector 1 "first") (vector 1))))
                   (rove:ok (equalp origins
                                    (and *datum-origin-capture*
                                         (if include-min-p (vector nil origin) (vector nil))))))
              (close-sql-iterator iterator)))))))

(rove:deftest fused-ungrouped-sum-preserves-transition-and-exhaustion
    (let ((*datum-origin-capture* t))
      (dolist (example (list (list nil +null+)
                             (list (list +null+) +null+)
                             (list (list 2147483647 +null+ 2) 2147483649)))
        (destructuring-bind (rows expected) example
          (let* ((closed nil)
                 (input (make-sql-iterator
                         (lambda () (when rows (values (vector (pop rows)) t)))
                         (lambda () (setf closed t))))
                 (descriptor '(:kind :sum :type :int8 :input (:col 1 :type :int4)))
                 (iterator (make-sorted-aggregate-iterator input nil (list descriptor))))
            (unwind-protect
                 (multiple-value-bind (row present origins) (sql-iterator-next iterator)
                   (rove:ok present)
                   (rove:ok (equalp row (vector expected)))
                   (rove:ok (equalp origins (vector nil)))
                   (rove:ok (not (nth-value 1 (sql-iterator-next iterator)))))
              (close-sql-iterator iterator))
            (rove:ok closed))))))

(rove:deftest stored-routine-sum-reader-resolves-the-descriptor-for-each-row
    (let* ((signature '("public" "sum_input" (:int8)))
           (call (list :func "sum_input" '((:cast (:col 1 :type :int4) :type :int8))
                       :type :int8 :routine-signature signature))
           (reader (prepare-sum-routine-column-reader call))
           (old-lookup (symbol-function 'lookup-stored-routine-for-call))
           (old-evaluate (symbol-function 'evaluate-stored-scalar-routine))
           (descriptor :first))
      (rove:ok (functionp reader))
      (when reader
        (unwind-protect
             (progn
               (setf (symbol-function 'lookup-stored-routine-for-call)
                     (lambda (expression &optional admitted-signature)
                       (assert (and (eq expression call) (eq admitted-signature signature)))
                       descriptor))
               (setf (symbol-function 'evaluate-stored-scalar-routine)
                     (lambda (routine arguments &rest options)
                       (declare (ignore options))
                       (cons routine arguments)))
               (rove:ok (equal '(:first -2147483648) (funcall reader #(-2147483648))))
               (setf descriptor :replacement)
               (rove:ok (equal (list :replacement +null+) (funcall reader (vector +null+)))))
          (setf (symbol-function 'lookup-stored-routine-for-call) old-lookup
                (symbol-function 'evaluate-stored-scalar-routine) old-evaluate)))
      (dolist (option '(:deferred-routine-defaults :index-inline-omitted
                        :portal-inline-unused-arguments :portal-inline-routine
                        :bootstrap-inline-evaluator :bootstrap-fixed-p))
        (rove:ok (null (prepare-sum-routine-column-reader (append call (list option t))))))))

(rove:deftest fused-sum-cancels-before-reading-another-row
    (dolist (scan-polls-p '(nil t))
      (let* ((*backend* (make-backend))
             (reads 0)
             (closed nil)
             (input (make-sql-iterator
                     (lambda ()
                       (when scan-polls-p (check-for-interrupts))
                       (when (= (incf reads) 1)
                         (setf (backend-cancel-pending *backend*) t)
                         (values #(1) t)))
                     (lambda () (setf closed t))))
             (sum (make-ungrouped-sum-iterator input '(:col 1 :type :int4) :int8 scan-polls-p)))
        (unwind-protect
             (let ((failure (handler-case (progn (sql-iterator-next sum) nil)
                              (pg-error (error) error))))
               (rove:ok (and failure (string= (pg-error-sqlstate failure) "57014")))
               (rove:ok (= reads 1)))
          (close-sql-iterator sum))
        (rove:ok closed))))

(rove:deftest fused-sum-evaluates-prepared-routine-over-widened-column
    (dolist (*datum-origin-capture* '(nil t))
      (let* ((*statement-statistics-store* nil)
             (seen nil)
             (rows (list (vector 99 7) (vector 99 +null+) (vector 99 -3)))
             (input (make-sql-iterator (lambda () (when rows (values (pop rows) t)))))
             (argument '(:cast (:col 2 :type :int4) :int8 :type :int8))
             (evaluate (lambda (value)
                         (push value seen)
                         (if (eq value +null+) +null+ (* value 2))))
             (expression (list :func "f" (list argument)
                               :portal-unary-routine-evaluator evaluate :type :int8))
             (descriptor (list :kind :sum :type :int8 :input expression))
             (iterator (make-sorted-aggregate-iterator input nil (list descriptor))))
        (unwind-protect
             (multiple-value-bind (row present origins) (sql-iterator-next iterator)
               (rove:ok present)
               (rove:ok (equalp row (vector 8)))
               (rove:ok (equalp origins (and *datum-origin-capture* (vector nil))))
               (rove:ok (equal (reverse seen) (list 7 +null+ -3))))
          (close-sql-iterator iterator)))))

(rove:deftest portal-concat-routine-length-uses-the-bound-body
    (let* ((*statement-statistics-store* nil)
           (routine (make-pg-routine :name "portal_concat" :oid 20001 :language :sql
                                     :argument-types '(:text) :result-type :text
                                     :strict-p t :volatility :immutable :source "SELECT $1 || '月'"))
           (signature (pg-routine-signature routine))
           (routine-map (make-hash-table :test #'equal))
           (input (list :const "é" :type :text))
           (call (list :func "portal_concat" (list input)
                       :type :text :routine-signature signature :routine-oid 20001))
           (characters (list :func "length" (list call) :type :int4 :builtin-argument-types '(:text)))
           (octets (list :func "octet_length" (list call) :type :int4 :builtin-argument-types '(:text))))
      (setf (gethash signature routine-map) routine)
      (bind-select-portal-inline-routines (list :targets (list (list :expr call))) routine-map)
      (rove:ok (string= "é月" (eval-expr call nil)))
      (setf (getf (cdddr call) :portal-unary-routine-evaluator)
            (lambda (value)
              (declare (ignore value))
              (error "The length consumer materialized the concatenation")))
      (rove:ok (= 2 (eval-expr characters nil)))
      (rove:ok (= 5 (eval-expr octets nil)))
      (setf (second input) +null+)
      (rove:ok (eq +null+ (eval-expr characters nil)))
      (rove:ok (eq +null+ (eval-expr octets nil)))))

(rove:deftest sorted-aggregate-replays-distinct-argument-pairs
    (let* ((rows (list #("a" "/") #("a" ":") #("a" ":") #("b" "=")))
           (source (make-sql-iterator (lambda () (when rows (values (pop rows) t))) nil))
           (descriptor
             (list :kind :string-agg :type :text
                   :input '(:array ((:col 1 :type :text) (:col 2 :type :text))
                            :type :text-array :typmod -1 :multidims nil)
                   :aggregate-sort '(:keys ((0 :text t) (1 :text nil)) :distinct-width 2)))
           (iterator (make-sorted-aggregate-iterator source nil (list descriptor))))
      (unwind-protect
           (multiple-value-bind (result present) (sql-iterator-next iterator)
             (rove:ok present)
             (rove:ok (equalp result #("b/a:a")))
             (rove:ok (not (nth-value 1 (sql-iterator-next iterator)))))
        (close-sql-iterator iterator))))

(rove:deftest sorted-aggregate-bound-keys-preserve-filter-and-order
    (let* ((rows (list (vector "c" +null+ t) #("e" 1 t) #("skip" 0 nil)
                       #("a" -1 t) #("b" 1 t)))
           (source (make-sql-iterator (lambda () (when rows (values (pop rows) t))) nil))
           (descriptor
             '(:kind :string-agg :type :text
               :input (:array ((:col 1 :type :text) (:const ":" :type :text))
                       :type :text-array :typmod -1 :multidims nil)
               :aggregate-filter (:col 3 :type :bool)
               :aggregate-sort
               (:keys ((2 :int4 nil) (3 :text nil))
                :order-inputs
                ((:case (((:binop "<" (:col 2 :type :int4) (:const 0 :type :int4) :type :bool)
                          (:const 20 :type :int4)))
                   (:binop "/" (:const 10 :type :int4) (:col 2 :type :int4) :type :int4)
                   :type :int4)
                 (:col 1 :type :text)))))
           (iterator (make-sorted-aggregate-iterator source nil (list descriptor))))
      (unwind-protect
           (progn
             (let* ((readers (bind-aggregate-order-readers (list descriptor)))
                    (keys (and readers (svref readers 0))))
               (rove:ok (and keys (functionp (svref keys 0)) (null (svref keys 1)))))
             (multiple-value-bind (result present) (sql-iterator-next iterator)
               (rove:ok present)
               (rove:ok (equalp result #("b:e:a:c")))
               (rove:ok (not (nth-value 1 (sql-iterator-next iterator))))))
        (close-sql-iterator iterator))))

(rove:deftest ordered-transition-errors-precede-aggregate-finalizers
    (with-query-temp-files ()
                           (let* ((descriptors '((:kind :json-agg :type :json :input (:col 1 :type :text))
                                                 (:kind :count-expr :type :int8
                                                  :aggregate-sort (:keys ((1 :record nil))))))
                                  (states (make-aggregate-transition-states descriptors))
                                  (key (make-sql-record :fields '(("f1" :json)) :values #("null")))
                                  (input (vector "x" (vector 1 key))))
                             (unwind-protect
                                  (progn
                                    (step-aggregate-transition-states states descriptors input 0)
                                    (step-aggregate-transition-states states descriptors input 0)
                                    ;; Lower the limit after accumulation so only the JSON finalizer can fail.
                                    (let ((*json-aggregate-output-max-bytes* 1))
                                      (rove:ok (signals-sqlstate-p "42883" (aggregate-transition-results states descriptors)))))
                               (close-aggregate-transition-states states)))))

(rove:deftest ordered-transition-retains-its-share-of-work-memory
    (with-query-temp-files ()
                           (let* ((descriptor '(:kind :array-agg :type :text-array
                                                :aggregate-sort (:keys ((0 :text nil)))))
                                  (descriptors (list descriptor descriptor))
                                  (states (make-aggregate-transition-states descriptors))
                                  (budget (query-sort-run-buffer-memory-limit
                                           (ordered-aggregate-transition-buffer (aref states 0)))))
                             (unwind-protect
                                  (progn
                                    (step-aggregate-transition-states states descriptors (vector #("a") #("b")) 0)
                                    (finish-ordered-aggregate states 0 descriptor)
                                    (finish-ordered-aggregate states 1 descriptor)
                                    (rove:ok (every (lambda (state) (= budget (query-row-spool-memory-limit state)))
                                                    states)))
                               (close-aggregate-transition-states states)))))

(rove:deftest sort-keys-read-projection-and-source-before-reuse
    (let* ((order '(((:col 2)) ((:sort-output 2)) ((:const 37))))
           (source (vector 5 7))
           (output (vector 11 +null+))
           (row (cons output source))
           (first (fill-sort-keys (make-array 3) order row))
           (candidate (make-array 3)))
      (setf (svref source 1) +null+ (svref output 1) 23)
      (rove:ok (eq candidate (fill-sort-keys candidate order row)))
      (rove:ok (equalp candidate (vector +null+ 23 37)))
      (rove:ok (equalp first (vector 7 +null+ 37)))
      (rove:ok (equalp (fill-sort-keys candidate order output) #(23 23 37)))))

(rove:deftest scalar-sort-item-charge-omits-singleton-marker
    (let ((row (make-query-sort-item 0 nil #(17)))
          (scalar (make-query-sort-item 0 t 17)))
      (rove:ok (= (- (projected-sort-item-charge row) (projected-sort-value-charge #(17)))
                  (projected-sort-item-charge scalar)))))

(cl-spec:defproperty compact-string-order-follows-first-difference
    ((prefix (range integer 0 256)) (suffix (range integer 0 32))
                                    (code (range integer 0 126)))
  (:about sql-string-compare)
  (:trials (:normal 500))
  (let* ((size (+ prefix 1 suffix))
         (left (make-string size :element-type 'base-char :initial-element #\x))
         (right (copy-seq left)))
    ;; Later bytes have the opposite order, including within the same word.
    (setf (schar left prefix) (code-char code)
          (schar right prefix) (code-char (1+ code)))
    (fill left #\z :start (1+ prefix))
    (fill right #\a :start (1+ prefix))
    (and (= -1 (sql-string-compare left right))
         (= 1 (sql-string-compare right left))
         (zerop (sql-string-compare left (copy-seq left))))))

(rove:deftest generated-compact-string-order
    (unit-check-property 'compact-string-order-follows-first-difference :expected-trials 500))

(rove:deftest text-order-matches-character-order-across-packed-layouts
    (flet ((check-order (left right)
             (let ((expected (cond ((string= left right) 0)
                                   ((string< left right) -1)
                                   (t 1))))
               (rove:ok (= expected (sql-string-compare left right)))
               (rove:ok (= (- expected) (sql-string-compare right left))))))
      (dolist (element-type '(base-char character))
        (dolist (size '(31 32 33 127 128))
          (let* ((left (make-array size :element-type element-type :initial-element #\a))
                 (right (copy-seq left))
                 (longer (make-array (1+ size) :element-type element-type :initial-element #\a))
                 (displaced (make-array size :element-type element-type
                                             :displaced-to longer :displaced-index-offset 1)))
            (check-order left right)
            (check-order left longer)
            (check-order left displaced)
            (dolist (position (remove-duplicates (list 0 7 8 30 (1- size))))
              (setf (char right position) (if (eq element-type 'base-char) #\b #\猫))
              (check-order left right)
              (setf (char right position) #\a)))))
      (check-order (make-array 64 :element-type 'base-char :initial-element #\a)
                   (make-array 64 :element-type 'character :initial-element #\a))))

(rove:deftest scalar-ordered-transition-accepts-false-and-null-datums
    (let* ((prepared
             (prepare-select (first (parse-statements
                                     "SELECT count(DISTINCT b ORDER BY b) FROM (VALUES (false),(true),(NULL)) v(b)"))))
           (descriptors (getf prepared :aggregates)))
      (dolist (arena-limit '(nil 65536))
        (let ((*query-sort-arena-limit-bytes* arena-limit))
          (with-query-temp-files ()
                                 (let ((states (make-aggregate-transition-states descriptors)))
                                   (unwind-protect
                                        (progn
                                          (dolist (datum (list nil nil t +null+))
                                            (let ((inputs (aggregate-input-row (vector datum) nil descriptors)))
                                              (rove:ok (eq datum (aref inputs 0)))
                                              (step-aggregate-transition-states states descriptors inputs 0)))
                                          (rove:ok (= 2 (aref (aggregate-transition-results states descriptors) 0))))
                                     (close-aggregate-transition-states states))))))))

(rove:deftest ordered-mode-retains-first-most-frequent-nonnull-value
    (let* ((directory (merge-pathnames (format nil "pg-ordered-mode-~a/" (gensym))
                                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (tied (list "b" +null+ "a" "a" "b" +null+ "c")))
      (ensure-directories-exist directory)
      (unwind-protect
           (loop for (budget arena-limit) in '((65536 nil) (1 nil) (1 65536))
                 do (let ((*query-sort-arena-limit-bytes* arena-limit))
                      (loop for (direction rows expected) in
                                                          (list (list nil tied "a") (list t tied "b")
                                                                (list nil (list +null+ +null+) +null+)
                                                                (list nil nil +null+))
                            do (with-query-temp-files ()
                                                      (let* ((descriptor (list :kind :mode :type :text
                                                                               :aggregate-sort (list :keys (list (list 0 :text direction)))))
                                                             (descriptors (list descriptor))
                                                             (states (vector (make-aggregate-transition-state descriptor budget))))
                                                        (unwind-protect
                                                             (progn
                                                               (dolist (value rows)
                                                                 (step-aggregate-transition-states states descriptors (vector (vector value)) 0))
                                                               (rove:ok (equal expected (aref (aggregate-transition-results states descriptors) 0))))
                                                          (close-aggregate-transition-states states)))))))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest discrete-percentile-uses-group-fraction-and-nonnull-rank
    (dolist (kind '(:mode :percentile-disc))
      (rove:ok (null (aggregate-index-order (list :kind kind :input '(:col 1 :type :int4)
                                                  :aggregate-sort '(:keys ((0 :int4 nil))))))))
  (let* ((directory (merge-pathnames (format nil "pg-percentile-disc-~a/" (gensym))
                                     (uiop:temporary-directory)))
         (*query-temp-directory* directory)
         (descriptor '(:kind :percentile-disc :type :text :direct-args ((:col 1 :type :float8))
                       :aggregate-sort (:keys ((0 :text nil)))))
         (descriptors (list descriptor)))
    (ensure-directories-exist directory)
    (unwind-protect
         (dolist (arena-limit '(nil 65536))
           (let ((*query-sort-arena-limit-bytes* arena-limit))
             (loop for (fraction expected) in (list '(0d0 "a") '(0.5d0 "b") '(1d0 "d")
                                                    (list +null+ +null+) '(1.5d0 "22003"))
                   do (with-query-temp-files ()
                                             (let ((states (vector (make-aggregate-transition-state descriptor 1))))
                                               (unwind-protect
                                                    (progn
                                                      (unless (eql fraction 1.5d0)
                                                        (dolist (value (list "d" +null+ "a" "b"))
                                                          (step-aggregate-transition-states states descriptors (vector (vector value)) 0)))
                                                      (rove:ok
                                                       (equal expected
                                                              (handler-case
                                                                  (aref (aggregate-transition-results states descriptors t (vector fraction)) 0)
                                                                (pg-error (condition) (pg-error-sqlstate condition))))))
                                                 (close-aggregate-transition-states states)))))))
      (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest sort-merge-pass-keeps-unneeded-runs
    (let* ((directory (merge-pathnames (format nil "pg-partial-merge-~a/" (gensym))
                                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (order (ordered-aggregate-sort-order (list :keys (list (list 0 :int4 nil))))))
      (ensure-directories-exist directory)
      (unwind-protect
           (with-query-temp-files ()
                                  (let* ((runs (loop for index from 3 downto 0
                                                     collect (write-query-sort-run
                                                              (list (make-query-sort-item index nil (vector 7 index)))
                                                              order)))
                                         (untouched (nthcdr 2 runs))
                                         (merged (merge-query-sort-run-pass runs order 3 #'identity)))
                                    (rove:ok (= (length merged) 3))
                                    (rove:ok (equal (cdr merged) untouched))
                                    (rove:ok (every #'probe-file untouched))
                                    (rove:ok (notany #'probe-file (subseq runs 0 2)))
                                    (let ((iterator (make-query-sort-merge-iterator merged order :delete-runs-p t)))
                                      (unwind-protect
                                           (progn
                                             (rove:ok
                                              (equal
                                               (loop for (item present) = (multiple-value-list (sql-iterator-next iterator))
                                                     while present
                                                     collect (list (aref (query-sort-item-row item) 1)
                                                                   (hash-table-count
                                                                    (query-temp-quota-stream-paths *query-temp-quota*))
                                                                   (hash-table-count
                                                                    (query-temp-quota-file-sizes *query-temp-quota*))))
                                               '((0 3 3) (1 2 2) (2 1 1) (3 1 1))))
                                             (rove:ok (zerop (hash-table-count
                                                              (query-temp-quota-stream-paths *query-temp-quota*))))
                                             (rove:ok (zerop (hash-table-count
                                                              (query-temp-quota-file-sizes *query-temp-quota*)))))
                                        (close-sql-iterator iterator)))
                                    (rove:ok (null (uiop:directory-files directory)))))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest merging-sort-runs-owns-each-decoded-row
    (let* ((directory (merge-pathnames (format nil "pg-sort-merge-~a/" (gensym))
                                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*query-sort-arena-limit-bytes* nil)
           (sort (list :keys (list (list 1 :int4 nil))))
           (rows (loop for index below 18
                       for size = (if (zerop (mod index 3)) 4500 (+ 128 index))
                       collect (vector (if (oddp index)
                                           (make-array size :element-type '(unsigned-byte 8)
                                                            :initial-element index)
                                           (make-string size :initial-element (code-char (+ #x400 index))))
                                       (mod index 3))))
           (expected (stable-sort (copy-list rows) #'< :key (lambda (row) (aref row 1)))))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (with-query-temp-files ()
                                    (let ((state (make-ordered-aggregate-state sort 128)))
                                      (unwind-protect
                                           (progn
                                             (dolist (row rows) (append-ordered-aggregate-row state row))
                                             (rove:ok (> (length (query-sort-run-buffer-runs
                                                                  (ordered-aggregate-transition-buffer state)))
                                                         2))
                                             (call-with-ordered-aggregate-input
                                              state sort
                                              (lambda (iterator order budget buffer)
                                                (declare (ignore order budget))
                                                (let ((actual
                                                        (loop
                                                          for (row present) = (multiple-value-list
                                                                               (next-ordered-aggregate-row iterator buffer))
                                                          while present collect row)))
                                                  (rove:ok (equalp actual expected))))))
                                        (close-aggregate-transition-state state))))
             (rove:ok (null (uiop:directory-files directory))))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest intermediate-sort-merge-preserves-frames-and-quota
    (let ((*query-temp-directory* (uiop:temporary-directory))
          (*query-temp-quota* (make-query-temp-quota 65536)))
      (with-query-temp-files ()
                             (let* ((order '(((:sort-output 3 :type :int4)) ((:sort-output 4 :type :int4))))
                                    (buffer (make-query-sort-spill-buffer))
                                    (rows (vector (vector "first" "/" 1 -1)
                                                  (vector "second" "/" 1 -1)
                                                  (vector "third" "/" 1 -1)
                                                  (vector (make-string 600 :initial-element #\x) "/" 2 -1)
                                                  (vector "last" "/" 3 -1)))
                                    (forwarded
                                      (let* ((size (encode-query-sort-spill-item
                                                    (make-query-sort-item 0 nil (aref rows 0)) buffer))
                                             (expanded (+ size 4)))
                                        ;; The sequence starts after the frame and vector headers.
                                        ;; Encode zero as bigint so ordinary re-encoding would change its bytes.
                                        (assert (= 4 (aref buffer 5)))
                                        (replace buffer buffer :start1 14 :start2 10 :end2 size)
                                        (setf (aref buffer 0) (ash expanded -8)
                                              (aref buffer 1) (logand expanded 255)
                                              (aref buffer 5) 9)
                                        (page-set-u64 buffer 6 0)
                                        (subseq buffer 0 expanded)))
                                    (runs (loop for indices in '((0 2 4) (1 3))
                                                collect (with-query-temp-output (path stream t nil)
                                                          (dolist (index indices)
                                                            (if (zerop index)
                                                                (write-compact-sort-spill-frame
                                                                 stream path forwarded 0 (length forwarded))
                                                                (write-query-sort-spill-item
                                                                 stream path buffer
                                                                 (make-query-sort-item index nil (aref rows index)))))
                                                          path))))
                               (rove:ok (make-projected-sort-merge-reader order 175))
                               (rove:ok (null (make-projected-sort-merge-reader
                                               '(((:sort-output 3 :type :int8)) ((:sort-output 4 :type :int8)))
                                               175)))
                               (let ((read-item (make-projected-sort-merge-reader
                                                 '(((:sort-output 3 :type :int8)) ((:sort-output 4 :type :int8)))
                                                 232))
                                     (first (open-query-temp-input (first runs) t))
                                     (second (open-query-temp-input (second runs) t)))
                                 (unwind-protect
                                      (let* ((item (funcall read-item first buffer))
                                             (frame (query-sort-item-row item))
                                             (other (funcall read-item second buffer)))
                                        (rove:ok (sort-merge-frame-p frame))
                                        (rove:ok (and (sort-merge-frame-p (query-sort-item-row other))
                                                      (not (eq frame (query-sort-item-row other)))))
                                        (rove:ok (= 0 (query-sort-item-sequence item)))
                                        (rove:ok (eq item (funcall read-item first buffer)))
                                        (rove:ok (= 2 (query-sort-item-sequence item)))
                                        (rove:ok (equalp (aref rows 3)
                                                         (query-sort-item-row (funcall read-item second buffer)))))
                                   (finish-query-temp-stream first t)
                                   (finish-query-temp-stream second t)))
                               (let ((reader (make-query-sort-merge-iterator
                                              runs order :reuse-mode t))
                                     (first-item nil) (second-item nil))
                                 (unwind-protect
                                      (loop for row across rows for index from 0
                                            do (multiple-value-bind (item present)
                                                   (sql-iterator-next reader)
                                                 (rove:ok present)
                                                 (rove:ok (= index (query-sort-item-sequence item)))
                                                 (rove:ok (equalp row (query-sort-item-row item)))
                                                 (case index
                                                   (0 (setf first-item (cons item (query-sort-item-row item))))
                                                   (1 (setf second-item (cons item (query-sort-item-row item)))
                                                    (rove:ok (not (eq (car first-item) item)))
                                                    (rove:ok (not (eq (cdr first-item) (query-sort-item-row item)))))
                                                   (2 (rove:ok (eq (car first-item) item))
                                                    (rove:ok (eq (cdr first-item) (query-sort-item-row item))))
                                                   (3 (rove:ok (eq (car second-item) item))
                                                    (rove:ok (eq (cdr second-item) (query-sort-item-row item)))))))
                                   (close-sql-iterator reader)))
                               (let* ((merged (merge-query-sort-runs runs order #'identity 192))
                                      (input (open-query-temp-input merged t)))
                                 (unwind-protect
                                      (progn
                                        (rove:ok (every (lambda (path) (not (probe-file path))) runs))
                                        (let ((bytes (make-array (length forwarded) :element-type '(unsigned-byte 8))))
                                          (rove:ok (= (length bytes) (read-sequence bytes input)))
                                          (rove:ok (equalp forwarded bytes))
                                          (file-position input 0))
                                        (loop for row across rows for index from 0
                                              for item = (read-query-sort-spill-item input buffer)
                                              do (rove:ok (= index (query-sort-item-sequence item)))
                                                 (rove:ok (equalp row (query-sort-item-row item))))
                                        (rove:ok (eq +query-spill-eof+ (read-query-sort-spill-item input buffer))))
                                   (finish-query-temp-stream input t)
                                   (delete-query-temp-file merged)))
                               (rove:ok (zerop (query-temp-quota-used-bytes *query-temp-quota*)))))))

(rove:deftest continuous-percentile-interpolates-across-sorted-runs
    (let* ((directory (merge-pathnames (format nil "pg-percentile-cont-~a/" (gensym))
                                       (uiop:temporary-directory)))
           (*query-temp-directory* directory))
      (ensure-directories-exist directory)
      (unwind-protect
           (dolist (arena-limit '(nil 65536))
             (let ((*query-sort-arena-limit-bytes* arena-limit))
               (loop for (type rows expected) in
                                              (list '(:float8 (7d0 2d0 3d0) 2.5d0)
                                                    (list :interval (list (make-sql-interval 0 3 0) (make-sql-interval 0 1 0))
                                                          (make-sql-interval 0 1 43200000000)))
                     do (with-query-temp-files ()
                                               (let* ((sort (list :keys (list (list 0 type nil))))
                                                      (state (make-ordered-aggregate-state sort 1)))
                                                 (unwind-protect
                                                      (progn
                                                        (dolist (row rows) (append-ordered-aggregate-row state (vector row)))
                                                        (rove:ok (equalp expected (ordered-aggregate-percentile state sort 0.25d0 t))))
                                                   (close-aggregate-transition-state state)))))))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest percentile-arrays-sample-spilled-rows-in-rank-order
    (let* ((directory (merge-pathnames (format nil "pg-percentile-array-~a/" (gensym))
                                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (sort '(:keys ((0 :float8 nil))))
           (fractions (make-sql-array :element-type-id :float8 :elements (vector 0.25d0 0d0 +null+ 0.125d0)
                                      :dimensions '(2 2) :lower-bounds '(0 3))))
      (ensure-directories-exist directory)
      (unwind-protect
           (dolist (arena-limit '(nil 65536))
             (with-query-temp-files ()
                                    (let* ((*query-sort-arena-limit-bytes* arena-limit)
                                           (state (make-ordered-aggregate-state sort 1)))
                                      (unwind-protect
                                           (progn
                                             (dolist (row '(8d0 0d0)) (append-ordered-aggregate-row state (vector row)))
                                             (let ((result (ordered-aggregate-percentile-array state sort fractions t :float8)))
                                               (rove:ok (equalp (sql-array-elements result) (vector 2d0 0d0 +null+ 1d0)))
                                               (rove:ok (equal (sql-array-dimensions result) '(2 2)))
                                               (rove:ok (equal (sql-array-lower-bounds result) '(0 3)))))
                                        (close-aggregate-transition-state state)))))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest sql-octet-comparison-matches-integer-vector-order
    (loop for length in '(0 1 7 8 31 32 33 127 128)
          for left = (make-array length :element-type '(unsigned-byte 8) :initial-element 128)
          for right = (make-array (1+ length) :element-type '(unsigned-byte 8) :initial-element 128)
          do (rove:ok (= -1 (compare-3way left right)))
             (rove:ok (= 0 (compare-3way left (copy-seq left))))
             (dotimes (index length)
               (setf (aref right index) 127)
               (rove:ok (= (compare-integer-vectors left right) (compare-3way left right)))
               (setf (aref right index) 129)
               (rove:ok (= (compare-integer-vectors left right) (compare-3way left right)))
               (setf (aref right index) 128))))

(rove:deftest hypothetical-aggregates-rank-multiple-sort-keys
    (let* ((directory (merge-pathnames (format nil "pg-hypothetical-rank-~a/" (gensym))
                                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (sort '(:keys ((0 :int4 nil) (1 :int4 :desc-nulls-last))))
           (rows (list #(1 2) #(0 3) #(0 3) (vector 0 +null+) #(1 3) #(1 2) (vector +null+ 4))))
      (ensure-directories-exist directory)
      (unwind-protect
           (dolist (arena-limit '(nil 65536))
             (let ((*query-sort-arena-limit-bytes* arena-limit))
               (loop for (kind expected empty) in
                                               (list '(:hypothetical-rank 5 1)
                                                     '(:hypothetical-dense-rank 4 1)
                                                     (list :hypothetical-percent-rank (/ 4d0 7d0) 0d0)
                                                     '(:hypothetical-cume-dist 0.875d0 1d0))
                     do (with-query-temp-files ()
                                               (let ((state (make-ordered-aggregate-state sort 1)))
                                                 (unwind-protect
                                                      (progn
                                                        (rove:ok (= empty (ordered-aggregate-hypothetical state sort #(1 2) kind)))
                                                        (dolist (row rows) (append-ordered-aggregate-row state row))
                                                        (rove:ok (= expected (ordered-aggregate-hypothetical state sort #(1 2) kind))))
                                                   (close-aggregate-transition-state state)))))))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest aggregate-scope-releases-spills-before-outer-owner
    (with-test-temp-dir (directory)
      (let ((*query-temp-directory* directory) (sibling nil))
        (with-query-temp-files
          (setf sibling (with-query-temp-output (path stream t)
                          (write-query-sort-spill-item stream path (make-query-sort-spill-buffer) #(7))
                          path))
          (let* ((quota *query-temp-quota*)
                 (before (query-temp-quota-used-bytes quota))
                 (path nil)
                 (writer nil))
            (flet ((fail-after-spill ()
                     (with-aggregate-transition-states (states nil (vector (make-query-row-spool 1)))
                       (let ((spool (svref states 0)))
                         (query-row-spool-append spool #(123))
                         (setf path (query-row-spool-pathname spool)
                               writer (query-row-spool-output-stream spool))
                         (rove:ok (and (open-stream-p writer) (probe-file path)
                                       (> (query-temp-quota-used-bytes quota) before)))
                         (ereport "22012" "division by zero")))))
              (rove:ok (signals-sqlstate-p "22012" (fail-after-spill))))
            (rove:ok (and writer (not (open-stream-p writer))))
            (rove:ok (and path (not (probe-file path))))
            (rove:ok (and (= before (query-temp-quota-used-bytes quota)) (probe-file sibling)))))
        (rove:ok (not (probe-file sibling))))))

(rove:deftest failing-sort-input-releases-only-its-own-runs
    (let* ((directory (merge-pathnames (format nil "pg-sort-input-~a/" (gensym))
                                       (uiop:temporary-directory)))
           (*query-temp-directory* directory))
      (ensure-directories-exist directory)
      (unwind-protect
           (with-query-temp-files ()
                                  (let* ((sibling (with-query-temp-output (path stream t)
                                                    (write-query-sort-spill-item stream path (make-query-sort-spill-buffer) #(7))
                                                    path))
                                         (position 0)
                                         (charged nil)
                                         (quota *query-temp-quota*)
                                         (before (query-temp-quota-used-bytes quota))
                                         (input (make-sql-iterator
                                                 (lambda ()
                                                   (when (= position 10)
                                                     (setf charged (query-temp-quota-used-bytes quota))
                                                     (ereport "22012" "division by zero"))
                                                   (values (vector (incf position)) t)))))
                                    (rove:ok (signals-sqlstate-p "22012" (prepare-select-sort input '(((:sort-output 1 :type :int4))) nil nil t nil 128)))
                                    (rove:ok (and charged (> charged before)))
                                    (rove:ok (= before (query-temp-quota-used-bytes quota)))
                                    (rove:ok (probe-file sibling))))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest interrupted-sort-run-handoff-releases-quota
    (let* ((directory (merge-pathnames (format nil "pg-sort-handoff-~a/" (gensym))
                                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (original (symbol-function 'write-query-sort-run)))
      (ensure-directories-exist directory)
      (unwind-protect
           (with-query-temp-files ()
                                  (setf (symbol-function 'write-query-sort-run)
                                        (lambda (items order buffer)
                                          (multiple-value-prog1 (funcall original items order buffer)
                                            (sb-thread:interrupt-thread sb-thread:*current-thread*
                                                                        (lambda () (ereport "57014" "handoff interrupted"))))))
                                  (let* ((row #(1))
                                         (input (make-sql-iterator
                                                 (lambda () (when row (values (shiftf row nil) t))))))
                                    (rove:ok (signals-sqlstate-p "57014" (prepare-select-sort input '(((:sort-output 1 :type :int4))) nil nil t nil 1)))
                                    (rove:ok (zerop (query-temp-quota-used-bytes *query-temp-quota*)))
                                    (rove:ok (null (uiop:directory-files directory)))))
        (setf (symbol-function 'write-query-sort-run) original)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest interrupted-sort-reader-handoff-releases-quota
    (let* ((directory (merge-pathnames (format nil "pg-sort-reader-~a/" (gensym))
                                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (original (symbol-function 'make-query-sort-merge-iterator)))
      (ensure-directories-exist directory)
      (unwind-protect
           (with-query-temp-files ()
                                  (setf (symbol-function 'make-query-sort-merge-iterator)
                                        (lambda (runs order &rest options &key delete-runs-p &allow-other-keys)
                                          (multiple-value-prog1
                                              (apply original runs order options)
                                            (when delete-runs-p
                                              (sb-thread:interrupt-thread
                                               sb-thread:*current-thread*
                                               (lambda () (ereport "57014" "reader handoff interrupted")))))))
                                  (let* ((position 0)
                                         (reader nil)
                                         (input (make-sql-iterator
                                                 (lambda ()
                                                   (when (< position 20)
                                                     (values (vector (mod (incf position) 2)) t))))))
                                    (rove:ok (handler-case
                                                 (unwind-protect
                                                      (progn
                                                        (prepare-select-sort
                                                         input '(((:sort-output 1 :type :int4))) nil nil t nil 128
                                                         (lambda (iterator) (setf reader iterator)))
                                                        nil)
                                                   (close-sql-iterator reader))
                                               (pg-error (condition) (equal "57014" (pg-error-sqlstate condition)))))
                                    (rove:ok reader)
                                    (rove:ok (zerop (query-temp-quota-used-bytes *query-temp-quota*)))
                                    (rove:ok (null (uiop:directory-files directory)))))
        (setf (symbol-function 'make-query-sort-merge-iterator) original)
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest aggregate-fingerprint-retains-sort-direction-and-distinct
    (flet ((shape (direction width value)
             (let* ((input (list :const value :type :int4))
                    (sort (list :keys (list (list 0 :int4 direction)) :distinct-width width))
                    (key (make-sql-expression-key
                          :value (list :aggregate :count-expr :int8 (list :ordered-input input sort)))))
               (statement-expression-shape (list :col 1 :type :int8 :aggregate-key key)))))
      (rove:ok (equal (shape nil 1 7) (shape nil 1 8)))
      (rove:ok (not (equal (shape nil 1 7) (shape t 1 7))))
      (rove:ok (not (equal (shape nil 1 7) (shape nil nil 7))))))

(rove:deftest sort-comparison-preserves-ties-and-null-ordering
    (dolist (cached-p '(nil t))
      (flet ((item (sequence value)
               (let ((row (vector value)))
                 (make-query-sort-item sequence (when cached-p row) row)))
             (order (direction)
               (list (cons '(:sort-output 1 :type :int8) direction))))
        (let ((first (item 0 -7))
              (second (item 1 -7))
              (larger (item 2 17))
              (wide (item 3 +int8-max+))
              (missing (item 4 +null+)))
          (rove:ok (select-sort-item-less-p first second (order nil)))
          (rove:ok (not (select-sort-item-less-p second first (order t))))
          (rove:ok (select-sort-item-less-p first larger (order nil)))
          (rove:ok (select-sort-item-less-p larger first (order t)))
          (rove:ok (select-sort-item-less-p larger wide (order nil)))
          (rove:ok (select-sort-item-less-p missing first (order :asc-nulls-first)))
          (rove:ok (select-sort-item-less-p first missing (order :desc-nulls-last)))))))

(rove:deftest radix-sort-integer-pair-indices-preserves-ties
    (dolist (width '(32 64))
      (let* ((minimum (- (ash 1 (1- width))))
             (maximum (1- (- minimum)))
             (leading (make-array 7 :element-type (list 'signed-byte width)
                                    :initial-contents (list minimum 0 0 minimum maximum 0 0)))
             (trailing (make-array 7 :element-type (list 'signed-byte width)
                                     :initial-contents (list 7 1 1 9 -9 minimum maximum)))
             (scratch (make-array 7 :element-type '(unsigned-byte 32)))
             (buckets (make-array 256 :element-type '(unsigned-byte 32))))
        (dolist (desc-leading '(nil t))
          (dolist (desc-trailing '(nil t))
            (let* ((input (make-array 7 :element-type '(unsigned-byte 32)
                                        :initial-contents '(0 1 2 3 4 5 6)))
                   (order (ordered-aggregate-sort-order
                           (list :keys (list (list 0 (if (= width 32) :int4 :int8) desc-leading)
                                             (list 1 (if (= width 32) :int4 :int8) desc-trailing)))))
                   (items (loop for index below 7
                                collect (make-query-sort-item
                                         index (vector (aref leading index)
                                                       (aref trailing index)) nil)))
                   (expected (mapcar #'query-sort-item-sequence
                                     (stable-sort items
                                                  (lambda (a b)
                                                    (select-sort-item-less-p a b order))))))
              (rove:ok (equal expected
                              (coerce (radix-sort-integer-pair-indices
                                       input scratch buckets leading trailing
                                       desc-leading desc-trailing)
                                      'list)))))))))

(rove:deftest radix-sort-polls-between-histogram-chunks
    (let* ((size 65537)
           (indices (make-array size :element-type '(unsigned-byte 32) :initial-element 0))
           (scratch (make-array size :element-type '(unsigned-byte 32) :initial-element 0))
           (buckets (make-array 256 :element-type '(unsigned-byte 32)))
           (keys (make-array size :element-type '(signed-byte 64) :initial-element 7))
           (original (symbol-function 'check-for-interrupts))
           (polls 0))
      (unwind-protect
           (progn
             (setf (symbol-function 'check-for-interrupts)
                   (lambda ()
                     (when (= (incf polls) 2)
                       (ereport "57014" "radix sort interrupted"))))
             (rove:ok (signals-sqlstate-p "57014" (radix-sort-integer-pair-indices indices scratch buckets keys keys nil nil)))
             (rove:ok (= (aref buckets 7) 65536)))
        (setf (symbol-function 'check-for-interrupts) original))))

(cl-spec:defproperty packed-projection-keeps-independent-rows
    ((key (range integer -2147483648 2147483647)) (datum (range integer -1000000000 1000000000)))
  (:about make-integer-projection-run)
  (:trials (:normal 32))
  (let* ((a (make-query-sort-item 12 (vector key) (vector datum +null+)))
         (b (make-query-sort-item 13 (vector key) (vector +null+ (- datum))))
         (run (make-integer-projection-run a '(((:col 1 :type :int4))) 8192))
         (pack (compact-sort-run-pack-row run)))
    (and (eq :accepted (funcall pack a 0))
         (eq :accepted (funcall pack b 1))
         (let* ((first (read-compact-sort-run-item run 0))
                (saved (query-sort-item-row first))
                (other (read-compact-sort-run-item run 1 first)))
           (and (equalp saved (query-sort-item-row a))
                (equalp other b)
                (not (eq saved (query-sort-item-row other))))))))

(rove:deftest projected-sort-preserves-ties-spill-and-fallback
    (unit-check-property 'packed-projection-keeps-independent-rows)
  (dolist (mode '(:resident :spill :wide-key :null-key :text))
    (let* ((*query-temp-directory* (uiop:temporary-directory))
           (*query-temp-quota* (make-query-temp-quota (if (eq mode :spill) 4194304 0)))
           (size (case mode (:resident 1000) (:spill 4000) (t 101)))
           (order '(((:col 1 :type :int8) . t) ((:col 2 :type :int4))))
           (buffer (make-query-sort-run-buffer :order order :memory-limit 65536 :compact-key-slots :projection))
           (reader nil)
           (expected nil))
      (with-query-temp-files ()
                             (unwind-protect
                                  (progn
                                    (dotimes (i size)
                                      (let* ((special (when (= i 100) mode))
                                             (k (case special (:wide-key (ash 1 40)) (:null-key +null+) (t (- (mod i 7) 3))))
                                             (v (if (eq special :text) "late" (if (evenp i) +null+ i)))
                                             (item (make-query-sort-item i (vector k (mod i 3)) (vector i v))))
                                        (push item expected)
                                        (offer-projected-sort-item buffer item))
                                      (when (= i 99) (rove:ok (query-sort-run-buffer-compact-run buffer))))
                                    (rove:ok (eq (not (null (member mode '(:resident :spill))))
                                                 (not (null (query-sort-run-buffer-compact-run buffer)))))
                                    (rove:ok (eq (eq mode :spill) (not (null (query-sort-run-buffer-runs buffer)))))
                                    (setf reader (finish-query-sort-run-buffer buffer))
                                    (let ((actual (loop for item = (sql-iterator-next reader)
                                                        while item collect (copy-seq item))))
                                      (rove:ok (equalp actual (sort expected (lambda (a b) (select-sort-item-less-p a b order)))))))
                               (when reader (close-sql-iterator reader))
                               (close-query-sort-run-buffer buffer))))))

(rove:deftest packed-sort-charge-excludes-earlier-spills
    (let* ((*query-temp-directory* (uiop:temporary-directory))
           (*query-temp-quota* (make-query-temp-quota 4194304))
           (buffer (make-query-sort-run-buffer :order '(((:col 1 :type :int4)))
                                               :memory-limit 65536 :compact-key-slots :projection))
           (wide (make-query-sort-item 0 #(0) (vector (make-string 65536 :element-type 'base-char
                                                                         :initial-element #\x))))
           (expected 0))
      (with-query-temp-files
        (unwind-protect
             (progn
               (offer-projected-sort-item buffer wide)
               (rove:ok (query-sort-run-buffer-runs buffer))
               (loop for i from 1 to 100
                     for item = (make-query-sort-item i (vector i) (vector i))
                     do (incf expected (projected-sort-item-charge item))
                        (offer-projected-sort-item buffer item))
               (rove:ok (query-sort-run-buffer-compact-run buffer))
               (rove:ok (= expected (query-sort-run-buffer-bytes buffer)))
               (rove:ok (= (projected-sort-item-charge wide)
                           (query-sort-run-buffer-max-item-bytes buffer))))
          (close-query-sort-run-buffer buffer)))))

(rove:deftest packed-sort-charges-late-variable-width-values
    (dolist (layout '(:projection :window))
      (let* ((buffer (make-query-sort-run-buffer :order '(((:sort-output 1)))
                                                 :memory-limit 65536 :compact-key-slots layout))
             (expected 0)
             (wide (make-string 1024 :element-type 'base-char :initial-element #\x)))
        (unwind-protect
             (dotimes (i 101)
               (let* ((key (vector i))
                      (row (vector (if (= i 100) wide i) +null+))
                      (item (if (eq layout :window)
                                (make-query-sort-item-with-metadata i nil (cons key row) nil #(1))
                                (make-query-sort-item i key row))))
                 (incf expected (projected-sort-item-charge item))
                 (offer-projected-sort-item buffer item)
                 (when (>= i 99)
                   (rove:ok (eq (= i 99) (not (null (query-sort-run-buffer-compact-run buffer)))))
                   (rove:ok (= expected (query-sort-run-buffer-bytes buffer)))
                   (rove:ok (= (projected-sort-item-charge item)
                               (query-sort-run-buffer-max-item-bytes buffer))))))
          (close-query-sort-run-buffer buffer)))))

(rove:deftest packed-window-runs-preserve-ties-and-late-fallback
    (dolist (size '(81 1000 4000))
      (let* ((*query-temp-directory* (uiop:temporary-directory))
             (*query-temp-quota* (make-query-temp-quota (if (> size 1000) 4194304 0)))
             (buffer (make-query-sort-run-buffer
                      :order '(((:sort-output 1) . t) ((:sort-output 2)))
                      :memory-limit 65536 :compact-key-slots :window))
             (reader nil))
        (with-query-temp-files ()
                               (unwind-protect
                                    (flet ((row (i)
                                             (cons (vector (- (mod i 3) 1) (mod i 2))
                                                   (vector i (if (and (= size 81) (= i 80)) (ash 1 40) (- i)) +null+))))
                                      (dotimes (i size)
                                        (let ((item (make-query-sort-item-with-metadata i nil (row i) nil #(77))))
                                          (offer-projected-sort-item buffer item))
                                        (when (= i 79) (rove:ok (query-sort-run-buffer-compact-run buffer))))
                                      (rove:ok (eq (= size 81) (null (query-sort-run-buffer-compact-run buffer))))
                                      (rove:ok (eq (> size 1000) (not (null (query-sort-run-buffer-runs buffer)))))
                                      (setf reader (finish-query-sort-run-buffer buffer))
                                      (let ((actual (loop for item = (sql-iterator-next reader)
                                                          while item collect (list (query-sort-item-sequence item)
                                                                                   (query-sort-item-row item)
                                                                                   (query-sort-item-with-metadata-presence item)))))
                                        (rove:ok (equalp actual
                                                         (loop for k downfrom 2 to 0 append
                                                                                     (loop for v below 2 append
                                                                                                         (loop for i from k below size by 3
                                                                                                               when (= v (mod i 2)) collect (list i (row i) #(77)))))))))
                                 (close-sql-iterator reader)
                                 (close-query-sort-run-buffer buffer)))
        (rove:ok (zerop (query-temp-quota-used-bytes *query-temp-quota*))))))

(rove:deftest compact-ordered-run-hands-off-without-a-temp-file
    (dolist (fallback-p '(nil t))
      (let ((*query-temp-directory* (uiop:temporary-directory))
            (*query-temp-quota* (make-query-temp-quota 0)))
        (with-query-temp-files ()
                               (let* ((state (make-ordered-aggregate-state '(:keys ((2 :int4 t) (3 :int4 nil))) 65536))
                                      (buffer (ordered-aggregate-transition-buffer state))
                                      (reader nil))
                                 (unwind-protect
                                      (progn
                                        (append-ordered-aggregate-row state #("x" "/" 2 -1))
                                        (append-ordered-aggregate-row state #("y" ":" 2 -1))
                                        (rove:ok (null (query-sort-run-buffer-compact-run buffer)))
                                        (dotimes (index 80)
                                          (append-ordered-aggregate-row state #("y" ":" 2 -1)))
                                        (rove:ok (= 82 (compact-sort-run-count (query-sort-run-buffer-compact-run buffer))))
                                        (append-ordered-aggregate-row state (vector "z" ":" (if fallback-p +null+ 3) -2))
                                        (rove:ok (eq fallback-p (null (query-sort-run-buffer-compact-run buffer))))
                                        (rove:ok (null (query-sort-run-buffer-runs buffer)))
                                        (multiple-value-bind (sorted method) (finish-query-sort-run-buffer buffer)
                                          (setf reader sorted)
                                          (rove:ok (eq method :in-memory)))
                                        (rove:ok (null (query-sort-run-buffer-compact-run buffer)))
                                        (close-query-sort-run-buffer buffer)
                                        (rove:ok (equal (cons 82 (loop for index below 82 collect index))
                                                        (loop for (item present) = (multiple-value-list (sql-iterator-next reader))
                                                              while present collect (query-sort-item-sequence item))))
                                        (rove:ok (zerop (query-temp-quota-used-bytes *query-temp-quota*))))
                                   (close-sql-iterator reader)
                                   (close-query-sort-run-buffer buffer)))))))

(rove:deftest compact-run-rejection-keeps-the-ordinary-prefix-charge
    (let* ((state (make-ordered-aggregate-state '(:keys ((2 :int4 nil) (3 :int4 t))) 65536))
           (buffer (ordered-aggregate-transition-buffer state))
           (valid #("x" "/" 2 -1))
           (rejected (vector "x" "/" +null+ -1))
           (charge (projected-sort-item-charge (make-query-sort-item 0 nil valid)))
           (rejected-charge (projected-sort-item-charge (make-query-sort-item 0 nil rejected))))
      (unwind-protect
           (progn
             (loop while (< (+ (query-sort-run-buffer-bytes buffer) rejected-charge) 8192)
                   do (append-ordered-aggregate-row state valid)
                   when (>= (+ (query-sort-run-buffer-bytes buffer) charge) 8192) do (return))
             (let ((before (query-sort-run-buffer-bytes buffer)))
               (rove:ok (and (plusp before) (null (query-sort-run-buffer-compact-run buffer))))
               (rove:ok (>= (+ before rejected-charge) 8192))
               (append-ordered-aggregate-row state rejected)
               (rove:ok (= (+ before rejected-charge) (query-sort-run-buffer-bytes buffer)))
               (rove:ok (null (query-sort-run-buffer-compact-key-slots buffer)))))
        (close-query-sort-run-buffer buffer))))

(rove:deftest binary-wide-octet-fields-use-available-datarow-space
    (let* ((octets (make-array 1260 :element-type '(unsigned-byte 8) :initial-element 65))
           (expected (concatenate '(vector (unsigned-byte 8)) #(68)
                                  (u32-to-bytes (+ (length octets) 10))
                                  (u16-to-bytes 1)
                                  (u32-to-bytes (length octets)) octets))
           (buffer (make-array (length expected) :element-type '(unsigned-byte 8)))
           (*select-result-formats* #(1)))
      (dolist (type '(:text :varchar :bytea))
        (let ((targets (list (list :type type))))
          (rove:ok (eql (length buffer) (encode-small-select-data-row (vector octets) targets buffer)))
          (rove:ok (equalp expected buffer))
          (rove:ok (null (encode-small-select-data-row (vector octets) targets buffer 1)))))))

(rove:deftest spilled-fetch-replays-packed-runs-and-ordinary-rows
    (let ((original (fdefinition 'exec-fetch-cursor))
          (portal (make-extended-portal :result-formats #(1)))
          (cursor (make-extended-portal :scroll-spool t))
          (narrow (make-array 256 :element-type '(unsigned-byte 8) :initial-element 65))
          (wide (make-string 630 :element-type 'character :initial-element #\λ))
          (oversized (make-array 4200 :element-type '(unsigned-byte 8) :initial-element 66))
          (*backend* nil)
          (*query-temp-directory* (uiop:temporary-directory)))
      (unwind-protect
           (dolist (mode '(:packed :finite-quota :oversized))
             (setf (fdefinition 'exec-fetch-cursor)
                   (lambda (stream ast &optional receive finish)
                     (declare (ignore stream ast))
                     (dotimes (index 150)
                       (funcall receive (vector (cond ((eq mode :oversized) oversized)
                                                      ((= index 75) wide)
                                                      (t narrow)))))
                     (funcall finish)
                     150))
             (let ((*query-temp-file-limit-bytes* (when (eq mode :finite-quota) (* 1024 1024)))
                   ;; Permit one compact writer and a separate leased run.
                   (spool (make-compact-query-row-spool 16384))
                   (store nil))
               (with-query-temp-files ()
                                      (unwind-protect
                                           (let ((packed (spool-extended-fetch-rows
                                                          portal nil cursor spool '((:type :text)) t nil)))
                                             (rove:ok (query-row-spool-pathname spool))
                                             (query-row-spool-seal spool)
                                             (if (eq mode :packed)
                                                 (progn
                                                   (rove:ok (eql 150 packed))
                                                   (rove:ok (< (query-row-spool-count spool) 30))
                                                   (setf store (adopt-sealed-query-row-spool spool))
                                                   (let ((reader (make-query-replay-reader
                                                                  store :borrow-memory-p t :wire-text-slots '(#*10 #*1))))
                                                     (unwind-protect
                                                          (progn
                                                            (rove:ok (equalp (sql-iterator-next reader) (vector narrow)))
                                                            (let ((packet (sql-iterator-next reader)))
                                                              (rove:ok (eq t (svref packet 1)))
                                                              (rove:ok (array-displacement (svref packet 0))))
                                                            (rove:ok
                                                             (loop for (row present-p) = (multiple-value-list (sql-iterator-next reader))
                                                                   while present-p
                                                                     thereis
                                                                     (and (= (length row) 1) (equalp (svref row 0) (string->bytes wide))
                                                                          (array-displacement (svref row 0))))))
                                                       (close-sql-iterator reader))))
                                                 (progn
                                                   (rove:ok (null packed))
                                                   (rove:ok (= (query-row-spool-count spool) 150)))))
                                        (if store (close-query-replay-store store)
                                            (close-query-row-spool spool))))))
        (setf (fdefinition 'exec-fetch-cursor) original))))

(rove:deftest compact-ordered-runs-preserve-sequence-when-spilled
    (let ((*query-temp-directory* (uiop:temporary-directory)))
      (with-query-temp-files ()
                             (let* ((state (make-ordered-aggregate-state '(:keys ((2 :int4 nil) (3 :int4 t))) 65536))
                                    (buffer (ordered-aggregate-transition-buffer state))
                                    (text (make-string 127 :element-type 'base-char :initial-element #\a))
                                    (row (vector text ":" 0 0))
                                    (reader nil))
                               (unwind-protect
                                    (progn
                                      (dotimes (index 1000)
                                        (setf (svref row 2) (mod index 3)
                                              (svref row 3) (mod index 7))
                                        (append-ordered-aggregate-row state (copy-seq row)))
                                      (rove:ok (query-sort-run-buffer-runs buffer))
                                      (setf reader (finish-query-sort-run-buffer buffer))
                                      (rove:ok
                                       (equalp (loop for key below 3 append
                                                                     (loop for trailing downfrom 6 to 0 append
                                                                                                        (loop for seq below 1000
                                                                                                              when (and (= key (mod seq 3)) (= trailing (mod seq 7)))
                                                                                                                collect (make-query-sort-item seq nil (vector text ":" key trailing)))))
                                               (loop for (item present) = (multiple-value-list (sql-iterator-next reader))
                                                     while present collect item))
                                       "The full output and stable order match after merging compact runs"))
                                 (close-sql-iterator reader)
                                 (close-query-sort-run-buffer buffer))
                               (rove:ok (zerop (hash-table-count (query-temp-quota-stream-paths *query-temp-quota*))))
                               (rove:ok (zerop (query-temp-quota-used-bytes *query-temp-quota*)))))))

(rove:deftest compact-ordered-runs-preserve-mixed-int4-and-bigint-keys
    (let ((*query-temp-directory* (uiop:temporary-directory))
          (sort '(:keys ((2 :int4 nil) (3 :int8 t))))
          (keys #(-9223372036854775808 9223372036854775807 1 -1 0)))
      (with-query-temp-files ()
                             (let* ((state (make-ordered-aggregate-state sort 65536))
                                    (buffer (ordered-aggregate-transition-buffer state))
                                    (order (query-sort-run-buffer-order buffer))
                                    (rows (loop for index below 1800
                                                collect (vector "é" ":" (mod index 3) (aref keys (mod index 5)))))
                                    (reader nil))
                               (unwind-protect
                                    (progn
                                      (dolist (row rows) (append-ordered-aggregate-row state row))
                                      (rove:ok (query-sort-run-buffer-runs buffer))
                                      (rove:ok (typep (compact-sort-run-leading (query-sort-run-buffer-compact-run buffer))
                                                      '(simple-array (signed-byte 64) (*))))
                                      (setf reader (finish-query-sort-run-buffer buffer))
                                      (rove:ok (equalp
                                                (stable-sort (loop for row in rows for index from 0
                                                                   collect (make-query-sort-item index nil row))
                                                             (lambda (a b) (select-sort-item-less-p a b order)))
                                                (loop for (item present) = (multiple-value-list (sql-iterator-next reader))
                                                      while present collect item)))
                                      (rove:ok (zerop (query-temp-quota-used-bytes *query-temp-quota*))))
                                 (close-sql-iterator reader)
                                 (close-query-sort-run-buffer buffer))))))

(rove:deftest string-aggregate-widens-without-copying-partial-input
    (flet ((state ()
             (make-aggregate-transition-state '(:kind :string-agg :type :text) 4096)))
      (let ((value-state (state))
            (delimiter-state (state)))
        (append-string-aggregate-value value-state (vector "first" "🙂"))
        (append-string-aggregate-value value-state (vector +null+ "🙂"))
        (append-string-aggregate-value value-state (vector "second" "/"))
        (rove:ok (typep (string-aggregate-transition-buffer value-state) 'base-string))
        (append-string-aggregate-value value-state (vector "third🙂value" ","))
        (append-string-aggregate-value value-state (vector "!" +null+))
        (rove:ok (string= "first/second,third🙂value!" (string-aggregate-transition-buffer value-state)))
        (rove:ok (not (typep (string-aggregate-transition-buffer value-state) 'base-string)))
        (append-string-aggregate-value delimiter-state (vector "first" ","))
        (append-string-aggregate-value delimiter-state (vector "last" "-🙂-"))
        (rove:ok (string= "first-🙂-last" (string-aggregate-transition-buffer delimiter-state))))))

(rove:deftest short-string-aggregate-spans-preserve-growth-and-delimiters
    (loop for type in '(:bytea :text)
          for text-p = (eq type :text)
          for element-type = (if text-p 'character '(unsigned-byte 8))
          for value = (make-array 15 :element-type element-type
                                     :initial-element (if text-p #\猫 97))
          for delimiter = (make-array 1 :element-type element-type
                                        :initial-element (if text-p #\: 0))
          for empty = (subseq value 0 0)
          for large = (make-array 127 :element-type element-type
                                      :initial-element (if text-p #\月 98))
          for state = (make-aggregate-transition-state (list :kind :string-agg :type type) 4096)
          do (append-string-aggregate-value state (vector +null+ delimiter))
             (append-string-aggregate-value state (vector value delimiter))
             (dotimes (index 40)
               (append-string-aggregate-value state (vector value delimiter)))
             (append-string-aggregate-value state (vector empty delimiter))
             (append-string-aggregate-value state (vector value +null+))
             (append-string-aggregate-value state (vector large +null+))
             (let* ((result (string-aggregate-transition-buffer state))
                    (parts (append (list value)
                                   (loop repeat 40 append (list delimiter value))
                                   (list delimiter value large))))
               (rove:ok (equalp result (apply #'concatenate 'vector parts))))))

(rove:deftest aggregate-sort-uses-positional-argument-slots
    (flet ((sort-spec (sql)
             (let* ((query (first (parse-statements sql)))
                    (call (getf (first (getf query :targets)) :expr)))
               (multiple-value-bind (input type originals) (analyze-string-aggregate-input call nil)
                 (declare (ignore type))
                 (analyze-aggregate-sort call nil :string-agg input originals)))))
      (let ((distinct (sort-spec
                       "SELECT string_agg(DISTINCT 'a'::name, '/' ORDER BY 'a'::name USING > NULLS LAST)"))
            (ordinary (sort-spec
                       "SELECT string_agg('a', '/' ORDER BY 7 DESC, 7 ASC)")))
        (rove:ok (equal (getf distinct :keys) '((0 :text :desc-nulls-last 950) (1 :text nil))))
        (rove:ok (= (getf distinct :distinct-width) 2))
        (rove:ok (null (getf distinct :order-inputs)))
        (rove:ok (equal (getf ordinary :keys) '((2 :int4 t))))
        (rove:ok (equal (mapcar #'second (getf ordinary :order-inputs)) '(7))))))

(rove:deftest aggregate-order-preserves-explicit-sort-operators
    (let* ((query (first (parse-statements
                          "SELECT string_agg(a, ',' ORDER BY a USING OPERATOR(pg_catalog.>) NULLS LAST, b USING <)")))
           (call (getf (first (getf query :targets)) :expr))
           (order (getf (cdddr call) :call-order)))
      (rove:ok (equal (mapcar (lambda (key) (getf key :using)) order)
                      '(("pg_catalog" ">") ("<"))))
      (rove:ok (eq (getf (first order) :nulls) :last))))

(rove:deftest array-access-operand-mapping-preserves-fold-order
    (dolist (case '(((:array-subscript base (i j) :type :int4)
                     (i j base)
                     (:array-subscript (:mapped base) ((:mapped i) (:mapped j)) :type :int4))
                    ((:array-slice base ((lo hi) (nil last)) :type :int4-array)
                     (hi last lo base)
                     (:array-slice (:mapped base) (((:mapped lo) (:mapped hi)) (nil (:mapped last)))
                      :type :int4-array))))
      (destructuring-bind (original expected-order expected) case
        (let* ((source (copy-tree original))
               (visited nil)
               (mapped (map-analyzed-array-access-operands
                        (lambda (operand) (push operand visited) (list :mapped operand))
                        source)))
          (rove:ok (equal (reverse visited) expected-order))
          (rove:ok (equal mapped expected))
          (rove:ok (equal source original))))))

(rove:deftest analyzed-in-operand-mapping-preserves-order-and-ownership
    (let* ((original '(:in a (b c) nil :type :bool :array-left d :array-items (e f)
                       :comparisons ((g h) (i j)) :metadata untouched))
           (source (copy-tree original))
           (visited nil)
           (mapped (map-analyzed-in-operands
                    (lambda (operand) (push operand visited) (list :mapped operand))
                    source)))
      (rove:ok (equal (reverse visited) '(a b c d e f g h i j)))
      (rove:ok (equal source original))
      (rove:ok (equal (second mapped) '(:mapped a)))
      (rove:ok (equal (getf (cddddr mapped) :comparisons)
                      '(((:mapped g) (:mapped h)) ((:mapped i) (:mapped j)))))
      (rove:ok (eq (getf (cddddr mapped) :metadata) 'untouched))))

(rove:deftest having-pushdown-inspects-only-executable-operands
    (let* ((aggregate '(:col 1 :type :int4 :aggregate-output t))
           (volatile '(:func "nextval" nil))
           (subplan (list :subplan (make-sql-subplan)))
           (literal (list :const (list aggregate volatile subplan) :type :text)))
      (rove:ok (having-pushdown-safe-p literal))
      (dolist (operand (list aggregate volatile subplan))
        (rove:ok (not (having-pushdown-safe-p
                       (list :func "lower" (list operand)))))
        (rove:ok (having-pushdown-safe-p
                  (list :func "lower" (list literal) :saved operand))))))

(rove:deftest having-constant-in-checks-typed-operands
    (let* ((literal '(:const 1 :type :int4))
           (column '(:col 1 :type :int4))
           (expression (list :in literal (list literal) nil
                             :array-left literal :array-items (list literal)
                             :comparisons (list (list literal literal))
                             :metadata column)))
      (rove:ok (immutable-literal-expression-p expression))
      (dolist (option (list (cons :array-left column)
                            (cons :array-items (list column))
                            (cons :comparisons (list (list literal column)))))
        (let ((copy (copy-list expression)))
          (setf (getf (cddddr copy) (car option)) (cdr option))
          (rove:ok (not (immutable-literal-expression-p copy)))
          (rove:ok (not (nth-value 1 (having-gate-value (having-gate-skeleton copy)))))))))

(rove:deftest having-case-folding-keeps-branch-metadata-opaque
    (let* ((metadata (list :col 99 :type :bool))
           (condition (list :col 1 :type :bool))
           (expression (list :case (list (list condition '(:bool t) :saved metadata))
                             '(:bool nil) :type :bool :saved metadata))
           (skeleton (having-gate-skeleton expression)))
      (rove:ok (expression-contains-column-p expression))
      (rove:ok (equal (caar (second skeleton)) '(:having-opaque)))
      (rove:ok (eq (getf (cddr (first (second skeleton))) :saved) metadata))
      (rove:ok (not (nth-value 1 (having-gate-value skeleton))))
      (setf (caar (second expression)) '(:bool t))
      (rove:ok (not (expression-contains-column-p expression)))
      (rove:ok (immutable-literal-expression-p expression))
      (rove:ok (equal (multiple-value-list (having-gate-value expression)) '(t t)))))

(rove:deftest default-folding-preserves-opaque-operand-metadata
    (let* ((metadata (list :binop "/" '(:const 1 :type :int4) '(:const 0 :type :int4)
                           :type :int4))
           (setting (list :func "current_setting"
                          (list (list :cast '(:const "application_name" :type :name) :type :text :typmod -1))
                          :type :text :saved metadata))
           (branch (list (list :is-null setting nil :type :bool)
                         '(:const "missing" :type :text) :saved metadata))
           (expression (list :case (list branch) '(:const "found" :type :text) :type :text))
           (folded (fold-column-default expression))
           (retained (first (second folded)))
           (folded-setting (second (first retained))))
      (rove:ok (equal (third folded-setting) '((:const "application_name" :type :text :typmod -1))))
      (rove:ok (eq (getf (cdddr folded-setting) :saved) metadata))
      (rove:ok (eq (getf (cddr retained) :saved) metadata))))

(rove:deftest scalar-builtin-family-volatility-is-conservative
    (let ((*scalar-builtin-descriptors* (make-hash-table :test #'equal))
          (call '(:func "mixed" nil :type :bool)))
      (dolist (signature-states '(((:immutable :stable) :stable)
                                  ((:stable nil) nil)
                                  ((nil :volatile) :volatile)
                                  ((:immutable :immutable) :immutable)))
        (destructuring-bind (states expected) signature-states
          (setf (gethash "mixed" *scalar-builtin-descriptors*)
                (mapcar (lambda (state) (make-scalar-builtin :volatility state)) states))
          (rove:ok (eq (scalar-builtin-family-volatility "mixed") expected))
          (rove:ok (eq (having-immutable-function-p "mixed") (eq expected :immutable)))
          (rove:ok (eq (sort-projection-volatile-p call) (eq expected :volatile)))
          (let ((stored (append call '(:routine-oid 17000))))
            (rove:ok (analyzed-expression-volatile-p stored))
            (rove:ok (cte-volatile-call-p stored))
            (rove:ok (not (window-invariant-sort-key-p stored)))
            (rove:ok (not (dml-one-time-qualification-p stored))))
          (rove:ok (eq (dml-one-time-qualification-p call)
                       (not (null (member expected '(:immutable :stable))))))))))

(rove:deftest stored-sequence-dependencies-use-executable-operands
    (let* ((sequence '(:func "nextval" ((:const "public.real_seq" :type :text)) :type :int8))
           (metadata '(:func "setval" ((:const "fake_seq" :type :text)) :type :int8))
           (null-name (list :func "currval" (list (list :const +null+ :type :text)) :type :int8))
           (expression (list :case (list (list '(:bool nil) sequence))
                             null-name :type :int8 :saved metadata)))
      (rove:ok (equal (catalog-expression-sequence-names expression) '("real_seq")))
      (rove:ok (null (catalog-expression-sequence-names null-name :validate-p t)))
      (let ((condition (handler-case
                           (catalog-expression-sequence-names
                            '(:func "nextval" ((:parameter 1 :type :text)) :type :int8)
                            :validate-p t)
                         (pg-error (error) error))))
        (rove:ok (and condition (equal (pg-error-sqlstate condition) "0A000"))))))

(rove:deftest oid-alias-assignment-context
    (dolist (source '(:regclass :regtype :regnamespace))
      (dolist (target '(:int4 :int8))
        (rove:ok (sql-assignment-coercion-p source target))
        (rove:ok (not (sql-implicit-coercion-p source target))))
      (rove:ok (not (sql-assignment-coercion-p source :int2))))
  (dolist (edge '((:oid :oid8) (:oid8 :int8)))
    (rove:ok (apply #'sql-assignment-coercion-p edge))
    (rove:ok (not (apply #'sql-implicit-coercion-p edge))))
  (rove:ok (= #xffffffff (coerce-dml-assignment-value #xffffffff :oid :oid8 -1))))

(cl-spec:defproperty boolean-aggregates-track-only-nonnull-frame-rows
    ((pattern (range integer 0 242)) (width (range integer 1 4)))
  (:about make-invertible-window-range-aggregator)
  (:trials (:normal 96))
  ;; Five ternary digits give a mix of all-NULL, true, false and changing frames.
  (let* ((values (loop for i below 5 collect (case (mod (floor pattern (expt 3 i)) 3)
                                               (0 +null+) (1 t) (2 nil))))
         (sql (format nil "SELECT bool_and(b) OVER w, bool_or(b) OVER w, every(b) OVER w
                           FROM unnest(ARRAY[~{~a~^,~}]::boolean[]) WITH ORDINALITY AS d(b,i)
                           WINDOW w AS (ORDER BY i RANGE ~d PRECEDING) ORDER BY i"
                      (mapcar (lambda (item) (cond ((eq item +null+) "NULL") (item "true") (t "false"))) values)
                      width))
         (expected (loop for end from 1 to 5
                         for frame = (remove +null+ (subseq values (max 0 (- end width 1)) end))
                         for all = (if frame (every #'identity frame) +null+)
                         collect (list all (if frame (some #'identity frame) +null+) all))))
    (equal expected (subquery-test-rows sql))))

(rove:deftest boolean-aggregates-share-strict-transitions
    (unit-check-property 'boolean-aggregates-track-only-nonnull-frame-rows :seed 3633)
  (dolist (case '(("SELECT every(NULL), bool_or(NULL), pg_catalog.bool_and('1')" ((:null :null t)))
                  ("SELECT bool_or(false), every(true) WHERE false" ((:null :null)))
                  ("SELECT bool_or(DISTINCT b), bool_and(b ORDER BY b),
                             every(b) FILTER (WHERE b IS NOT FALSE),
                             bool_or(b) FILTER (WHERE b IS NOT TRUE)
                      FROM (VALUES (NULL),(true),(false),(NULL)) v(b)" ((t nil t nil)))))
    (rove:ok (equal (subquery-test-expected (second case)) (subquery-test-rows (first case)))
             (first case))))

(rove:deftest basic-aggregate-null-and-type-semantics
    (dolist (case '(("SELECT count(NULL),count(false),count(0),min(NULL),max(NULL)" ((0 1 1 :null :null)))
                    ("SELECT min(NULL::uuid),max(NULL::uuid)" ((:null :null)))
                    ("SELECT g,min(u)::text,max(u)::text FROM (VALUES
                       (1,'80000000-0000-0000-0000-000000000000'::uuid),
                       (2,NULL),(1,NULL),(1,'7fffffff-ffff-ffff-ffff-ffffffffffff'::uuid)
                      ) d(g,u) GROUP BY g ORDER BY g"
                     ((1 "7fffffff-ffff-ffff-ffff-ffffffffffff" "80000000-0000-0000-0000-000000000000")
                      (2 :null :null)))
                    ("SELECT count(d.x),min(d.x),max(d.x) FROM (SELECT 2 AS x UNION ALL SELECT NULL UNION ALL SELECT 1) d" ((2 1 2)))
                    ("SELECT min(d.x),max(d.x) FROM (SELECT 'b'::text AS x UNION ALL SELECT 'a'::text) d" (("a" "b")))
                    ("SELECT count(d.x),min(d.x),max(d.x),avg(d.x) FROM (SELECT 1 AS x WHERE false) d" ((0 :null :null :null)))
                    ("SELECT count(d.x),min(d.x),max(d.x) FROM (SELECT 1 AS x UNION ALL SELECT 2) d HAVING avg(d.x)>1" ((2 1 2)))))
      (rove:ok (equalp (subquery-test-expected (second case)) (subquery-test-rows (first case))) (first case))))

(rove:deftest ungrouped-aggregate-retains-ordered-input-values
    (rove:ok
     (equalp (subquery-test-expected '((3 6 "a" "a,c")))
             (subquery-test-rows
              "SELECT count(*),sum(d.n),min(d.v),string_agg(d.v, ',' ORDER BY d.n)
             FROM (VALUES (3,'c'::text),(1,'a'::text),(2,NULL::text)) d(n,v)"))))

(rove:deftest ungrouped-string-aggregates-use-current-row-arguments
    (rove:ok
     (equalp (subquery-test-expected '(("ab:c" "a/b!c" "a,b,c")))
             (subquery-test-rows
              "SELECT string_agg(v, sep), string_agg(v, alt),
                    string_agg(v, ',' ORDER BY n)
             FROM (VALUES (1,'a'::text,'?'::text,'?'::text),
                          (2,NULL::text,'-'::text,'-'::text),
                          (3,'b'::text,NULL::text,'/'::text),
                          (4,'c'::text,':'::text,'!'::text)) d(n,v,sep,alt)"))))

(rove:deftest large-string-aggregate-snapshots-retain-previous-spans
    (let* ((state (make-aggregate-transition-state '(:kind :string-agg :type :text) 65536))
           (prefix (make-string +string-aggregate-span-elements+
                                :element-type 'base-char :initial-element #\a))
           (middle (make-string (1- +string-aggregate-span-elements+)
                                :element-type 'base-char :initial-element #\b)))
      (append-string-aggregate-value state (vector prefix ":"))
      (let ((compact (string-aggregate-result state)))
        (append-string-aggregate-value state (vector +null+ ":"))
        (append-string-aggregate-value state (vector middle "|"))
        (append-string-aggregate-value state (vector "猫" ":"))
        (rove:ok (= 2 (length (string-aggregate-transition-previous-spans state))))
        (let ((wide (string-aggregate-result state)))
          (append-string-aggregate-value state (vector "x" +null+))
          (rove:ok (string= compact prefix))
          (rove:ok (string= wide (concatenate 'string prefix "|" middle ":猫")))
          (rove:ok (string= (string-aggregate-result state)
                            (concatenate 'string prefix "|" middle ":猫x"))))))
  (let* ((state (make-aggregate-transition-state '(:kind :string-agg :type :bytea) 65536))
         (prefix (make-array (1+ +string-aggregate-span-elements+) :element-type '(unsigned-byte 8)
                                                                   :initial-element 7))
         (delimiter (make-array 1 :element-type '(unsigned-byte 8) :initial-element 0))
         (suffix (make-array 1 :element-type '(unsigned-byte 8) :initial-element 255)))
    (append-string-aggregate-value state (vector prefix delimiter))
    (append-string-aggregate-value state (vector suffix delimiter))
    (rove:ok (equalp (string-aggregate-result state)
                     (concatenate '(vector (unsigned-byte 8)) prefix delimiter suffix)))))

(rove:deftest ungrouped-ordered-string-aggregate-preserves-filter-and-row-arguments
    (rove:ok
     (equalp (subquery-test-expected '(("b:a!c")))
             (subquery-test-rows
              "SELECT string_agg(v, sep ORDER BY n) FILTER (WHERE keep)
             FROM (VALUES (3000000000::bigint,'a'::text,':'::text,true),
                          (1000000000,'reject','?',false),
                          (2000000000,'b','/',true),
                          (5000000000,'reject','?',NULL::boolean),
                          (2500000000,NULL::text,'-',true),
                          (4000000000,'c','!',true)) d(n,v,sep,keep)"))))

(rove:deftest basic-aggregate-exact-average
    (dolist (case '(("SELECT avg(d.x)::text FROM (SELECT 1 AS x UNION ALL SELECT 0 UNION ALL SELECT 0) d" "0.33333333333333333333")
                    ("SELECT avg(d.x)::text FROM (SELECT -1 AS x UNION ALL SELECT 0 UNION ALL SELECT 0) d" "-0.33333333333333333333")
                    ("SELECT avg(d.x)::text FROM (SELECT 1 AS x UNION ALL SELECT 2) d" "1.5000000000000000")
                    ("SELECT avg(d.x)::text FROM (SELECT 1 AS x UNION ALL SELECT -1) d" "0.00000000000000000000")
                    ("SELECT avg(d.x)::integer FROM (SELECT 0 AS x UNION ALL SELECT 1) d" 1)
                    ("SELECT avg(d.x)::integer FROM (SELECT 0 AS x UNION ALL SELECT -1) d" -1)))
      (rove:ok (equalp (list (list (second case))) (subquery-test-rows (first case))) (first case))))

(rove:deftest aggregate-length-reader-requires-native-column-binding
    (let* ((column '(:col 1 :type :text))
           (call (list :func "length" (list column) :type :int4))
           (native (append call '(:builtin-argument-types (:text)))))
      (rove:ng (prepare-aggregate-length-column-reader call))
      (rove:ok (functionp (prepare-aggregate-length-column-reader native)))
      (rove:ng (prepare-aggregate-length-column-reader
                '(:func "length" ((:const "abc" :type :text))
                  :type :int4 :builtin-argument-types (:text))))))

(rove:deftest hash-build-length-requires-an-independent-slot
    (let* ((chars '(:kind :max :input (:func "length" ((:col 3 :type :text)) :type :int4 :builtin-argument-types (:text))))
           (bytes '(:kind :sum :input (:func "octet_length" ((:col 3 :type :text)) :type :int4 :builtin-argument-types (:text)))))
      (flet ((bind (key &rest descriptors)
               (hash-aggregate-build-lengths
                (list :hash-join (list :left-width 1 :right-width 2 :hash-keys (list #(0) (vector key) #(:text)))
                      '(:seq-scan) '(:seq-scan)) descriptors)))
        (rove:ok (bind 0 chars chars))
        (rove:ng (bind 0 chars bytes))
        (rove:ng (bind 1 chars))
        (rove:ng (bind '(:col 2 :type :text) chars))
        (rove:ok (eq :func (first (getf chars :input)))))))

(cl-spec:defproperty hash-build-length-preserves-null-and-unicode
    ((size (range integer 0 128)))
  (:about hash-aggregate-build-lengths)
  (:trials (:normal 24))
  (let ((text (make-string size :initial-element #\月)))
    (loop for left in '(nil t)
          for column in '(3 2)
          always
          (multiple-value-bind (bound project)
              (hash-aggregate-build-lengths
               (list :hash-join (list :build-left-p left :left-width (if left 2 1) :right-width (if left 1 2)
                                      :hash-keys '(#(0) #(0) #(:int4))) '(:seq-scan) '(:seq-scan))
               (list (list :kind :max :input (list :func "length" (list (list :col column :type :text))
                                                   :type :int4 :builtin-argument-types '(:text)))))
            (and (= column (second (getf (first bound) :input)))
                 (loop for v in (list text +null+) for expected in (list size +null+)
                       for row = (vector 42 v)
                       always (and (equalp (funcall project row) (vector 42 expected))
                                   (eq v (aref row 1)))))))))

(cl-spec:defproperty bound-group-inputs-preserve-sql-truth-values
    ((a (range integer -50000 50000)) (b (range integer -50000 50000)))
  (:about bind-grouped-aggregate-inputs aggregate-input-row)
  (:trials (:normal 64))
  (let* ((keys '((:binop "/" (:col 1 :type :int4) (:const 32 :type :int4) :type :int4)))
         (descriptors '((:kind :count)
                        (:kind :sum :input (:col 2 :type :int8))
                        (:kind :bool-and :input (:not (:col 3 :type :bool) :type :bool))
                        (:kind :bool-or :input
                         (:or (:col 3 :type :bool)
                          (:binop "<" (:col 2 :type :int8) (:const 5 :type :int8) :type :bool) :type :bool))))
         (rows (list (vector a b nil) (vector +null+ b t) (vector b +null+ +null+)
                     (vector b a +null+) (vector a +null+ nil)))
         (scratch (make-array 3))
         (read-row (bind-grouped-aggregate-inputs keys descriptors)))
    ;; Sort retains all projected rows, even after the input vector is reused.
    (equalp (mapcar (lambda (row) (funcall read-row (replace scratch row))) rows)
            (mapcar (lambda (row) (aggregate-input-row row keys descriptors)) rows))))

(rove:deftest scalar-group-keys-and-arguments-share-evaluation-order
    (unit-check-property 'bound-group-inputs-preserve-sql-truth-values :seed 3653)
  (rove:ok (null (bind-grouped-aggregate-inputs
                  '((:col 1 :type :int4))
                  '((:kind :count :aggregate-filter (:const nil :type :bool))))))
  (let ((*datum-origin-capture* t))
    (rove:ok (null (bind-grouped-aggregate-inputs '((:col 1 :type :int4)) '((:kind :count)))))))

(cl-spec:defproperty scalar-aggregate-readers-match-expression-evaluation
    ((a (range integer -50000 50000)) (b (range integer -50000 50000)))
  (:about bind-ungrouped-scalar-inputs aggregate-input-row)
  (:trials (:normal 50))
  (let* ((descriptors
           '((:kind :count)
             (:kind :sum :input (:binop "+" (:col 1 :type :int4) (:col 2 :type :int4) :type :int4))
             (:kind :min :input (:col 3 :type :text))
             (:kind :max :input (:col 4 :type :text))
             (:kind :sum :input (:func "length" ((:col 3 :type :text))
                                 :type :int4 :builtin-argument-types (:text)))
             (:kind :max :input (:func "octet_length" ((:col 3 :type :text))
                                 :type :int4 :builtin-argument-types (:text)))
             (:kind :count-expr :input (:func "length" ((:col 5 :type :bytea))
                                        :type :int4 :builtin-argument-types (:bytea)))))
         (scratch (make-array (length descriptors) :initial-element +null+))
         (read-row (bind-ungrouped-scalar-inputs descriptors scratch)))
    (loop for row in (list (vector a b (make-string (mod a 10) :initial-element #\月) "omega" (string->bytes "é"))
                           (vector +null+ b "βeta" +null+ +null+)
                           (vector b a +null+ "gamma" (string->bytes "")))
          always (progn
                   (funcall read-row row)
                   (equalp scratch (aggregate-input-row row nil descriptors))))))

(cl-spec:defproperty scalar-aggregate-consumes-borrowed-rows
    ((size (range integer 0 16)) (mask (range integer 0 65535)))
  (:about make-ungrouped-scalar-iterator)
  (:trials (:normal 64))
  (let* ((column '(:col 1 :type :int4))
         (descriptors (list '(:kind :count :type :int8)
                            (list :kind :count-expr :type :int8 :input column)
                            (list :kind :sum :type :int8 :input column)
                            (list :kind :min :type :int4 :input column)
                            (list :kind :max :type :int4 :input column)))
         (items (loop for i below size unless (logbitp i mask) collect (- i 7)))
         (slot (vector +null+))
         (index 0)
         (closed 0)
         (source (make-sql-iterator
                  (lambda ()
                    (when (< index size)
                      (setf (svref slot 0) (if (logbitp index mask) +null+ (- index 7)))
                      (incf index)
                      (values slot t)))
                  (lambda () (incf closed))))
         (iterator (make-sorted-aggregate-iterator source nil descriptors)))
    (and (unwind-protect
              (multiple-value-bind (row present) (sql-iterator-next iterator)
                (and present
                     (equalp row (vector size (length items)
                                         (if items (reduce #'+ items) +null+)
                                         (or (first items) +null+) (or (car (last items)) +null+)))
                     (not (nth-value 1 (sql-iterator-next iterator)))))
           (close-sql-iterator iterator))
         (= closed 1))))

(cl-spec:defproperty scalar-transitions-preserve-slot-order
    ((a (range integer -1000000 1000000)) (b (range integer -1000000 1000000)))
  (:about step-scalar-aggregate-states)
  (:trials (:normal 64))
  (let ((states (vector +null+ 0 (make-sum-transition :type :int8) +null+ 0 (make-average-transition)))
        (kinds #(:max :count-expr :sum :min :count :avg)))
    (step-scalar-aggregate-states states kinds (vector a +null+ (* 2 a) (- a) +null+ a))
    (step-scalar-aggregate-states states kinds (vector +null+ b +null+ +null+ +null+ b))
    (step-scalar-aggregate-states states kinds (vector b +null+ (* 2 b) (- b) +null+ +null+))
    (and (= (max a b) (svref states 0))
         (= 1 (svref states 1))
         (= (* 2 (+ a b)) (sum-transition-value (svref states 2)))
         (= (min (- a) (- b)) (svref states 3))
         (= 3 (svref states 4))
         (= 2 (average-transition-count (svref states 5)))
         (= (+ a b) (sql-numeric-coefficient (average-transition-sum (svref states 5)))))))

(cl-spec:defproperty exact-aggregates-preserve-published-results
    ((n (range integer -1000000 1000000)) (scale (range integer 0 12)))
  (:about accumulate-exact-total)
  (:trials (:normal 64))
  (let* ((states (vector (make-sum-transition :type :numeric) (make-average-transition)))
         (kinds #(:sum :avg))
         (values (list (make-sql-decimal n scale) +null+ 42
                       (make-sql-decimal (- n) scale) (make-sql-decimal 1 13)))
         (published nil)
         (expected nil)
         (count 0)
         (sum 0))
    (dolist (input values)
      (step-scalar-aggregate-states states kinds (vector input input))
      (unless (eq input +null+)
        (incf count)
        (setf sum (sql-numeric-accumulate sum input)))
      (push (list sum (sql-numeric-division sum count)) expected)
      (push (map 'list #'scalar-aggregate-transition-result states) published))
    (equalp expected published)))

(rove:deftest exact-aggregate-results-are-immutable
    (unit-check-property 'exact-aggregates-preserve-published-results)
  (rove:ok (equalp (subquery-test-expected '(("NaN" "NaN")))
                   (subquery-test-rows
                    "SELECT sum(n)::text,avg(n)::text FROM (VALUES
                       (1.20::numeric),(2.3::numeric),('Infinity'::numeric),
                       (4::numeric),('-Infinity'::numeric),(5::numeric)) v(n)"))))

(rove:deftest scalar-aggregate-uses-current-source-presence
    (let* ((*query-row-presence* #(7))
           (*datum-origin-capture* nil)
           (*statement-statistics-store* nil)
           (presence (list #(7) #() #(8)))
           (input (make-sql-iterator
                   (lambda ()
                     (when presence (values #() t nil nil (pop presence))))))
           (descriptors '((:kind :count :type :int8)
                          (:kind :count-expr :type :int8 :input (:tableoid 7 :table-oid 42 :type :oid))))
           (iterator (make-sorted-aggregate-iterator input nil descriptors)))
      (unwind-protect
           (progn
             (rove:ok (equalp #(3 1) (sql-iterator-next iterator)))
             (rove:ok (equalp #(7) *query-row-presence*)))
        (close-sql-iterator iterator))))

(cl-spec:defproperty materialized-groups-match-expression-comparison
    ((a (range integer -8 8)) (b (range integer -8 8))
                              (x (range integer -2 2)) (y (range integer -2 2)))
  (:about aggregate-group-prefix-equal-p)
  (:trials (:normal 128))
  (flet ((key (n) (if (zerop n) +null+ (ash n 61))))
    (let ((group (vector (key a) (key x)))
          (row (vector (key b) (key y) 17)))
      (let ((equal-p (aggregate-group-prefix-equal-p group row)))
        (and (eql equal-p (and (= a b) (= x y)))
             (eql equal-p (grouping-rows-equal-p '((:col 1) (:col 2)) group row)))))))

(rove:deftest grouped-transition-keys-ignore-trailing-inputs
    (unit-check-property 'materialized-groups-match-expression-comparison))

(cl-spec:defproperty fixed-aggregate-inputs-match-heap-row
    ((mask (range integer 0 7)) (n (range integer -32768 32767)))
  (:about make-fixed-aggregate-reader)
  (:trials (:normal 64))
  (let* ((columns (vector (make-pg-column :type :int2)
                          (make-pg-column :type :float8 :missing-value 9.5d0)
                          (make-pg-column :type :text)))
         (inputs '((:kind :sum :input (:col 2 :type :float8))
                   (:kind :count)
                   (:kind :min :input (:col 1 :type :int2))))
         (row (vector (if (logbitp 0 mask) +null+ n)
                      (if (logbitp 1 mask) +null+ (+ 0.25d0 n)) "tail"))
         (width (if (logbitp 2 mask) 1 3))
         (tuple (form-heap-tuple (subseq row 0 width) (subseq columns 0 width) 1 0 0 0 1))
         (decoded (deform-heap-tuple tuple columns)))
    (multiple-value-bind (reader fallback slots) (multiple-value-call #'make-fixed-aggregate-reader columns (fixed-aggregate-layout columns inputs t))
      (multiple-value-bind (values handled)
          (funcall reader tuple 0 (length tuple) (page-u16 tuple +heap-tuple-infomask-off+))
        (unless handled (setf values (funcall fallback tuple 0 (length tuple))))
        (and (eq handled (zerop mask))
             (equalp slots #(1 nil 0))
             (equalp (subseq values 0 2) (subseq decoded 0 2)))))))

(cl-spec:defproperty computed-scan-inputs-match-tuple-evaluation
    ((mask (range integer 0 15)) (n (range integer -50000 50000)))
  (:about make-computed-aggregate-reader aggregate-input-row)
  (:trials (:normal 64))
  (let* ((columns (vector (make-pg-column :type :int4)
                          (make-pg-column :type :bool)
                          (make-pg-column :type :int8 :missing-value 7)))
         (inputs '((:kind :bool-and :input (:col 2 :type :bool))
                   (:kind :count)
                   (:kind :sum :input (:binop "+" (:col 1 :type :int4) (:const 1 :type :int4) :type :int4))
                   (:kind :bool-or :input (:not (:col 2 :type :bool) :type :bool))
                   (:kind :every :input (:binop "<" (:col 3 :type :int8) (:const 0 :type :int8) :type :bool))))
         (width (if (logbitp 3 mask) 2 3)))
    (multiple-value-bind (reader fallback slots) (make-computed-aggregate-reader columns inputs)
      (and (equalp slots #(0 1 2 3 4))
           (loop for flag in (list nil t (if (logbitp 1 mask) +null+ nil))
                 for row = (vector (if (logbitp 0 mask) +null+ n) flag (if (logbitp 2 mask) +null+ n))
                 for tuple = (form-heap-tuple (subseq row 0 width) (subseq columns 0 width) 1 0 0 0 1)
                 for decoded = (deform-heap-tuple tuple columns)
                 for result = (read-visible-scalar-value reader fallback tuple 0 (length tuple)
                                                         (page-u16 tuple +heap-tuple-infomask-off+))
                 always (equalp result (aggregate-input-row decoded nil inputs)))))))

(rove:deftest computed-reader-borrows-only-fixed-scalar-rows
    (unit-check-property 'computed-scan-inputs-match-tuple-evaluation :seed 3654)
  (let ((columns (vector (make-pg-column :type :bool)))
        (input '(:kind :bool-and :input (:col 1 :type :bool))))
    (rove:ng (make-computed-aggregate-reader
              (concatenate 'vector columns (vector (make-pg-column :type :text))) (list input)))
    (dolist (other '((:kind :sum :input (:subplan 1 :type :int4))
                     (:kind :count :aggregate-filter (:const nil :type :bool))
                     (:kind :every :input (:col 1 :type :bool) :aggregate-sort (:scalar-input-p t))))
      (rove:ng (make-computed-aggregate-reader columns (list input other))))
    (multiple-value-bind (reader fallback) (make-computed-aggregate-reader columns (list input))
      (let ((tuple (form-heap-tuple #(nil) columns 1 0 0 0 1)))
        (rove:ok (equalp #(nil) (read-visible-scalar-value reader fallback tuple 0 (length tuple)
                                                           (page-u16 tuple +heap-tuple-infomask-off+))))))))

(rove:deftest fixed-aggregate-input-admission
    (unit-check-property 'fixed-aggregate-inputs-match-heap-row)
  (let ((columns (vector (make-pg-column :type :int2) (make-pg-column :type :float8)))
        (first '(:kind :min :input (:col 1 :type :int2))))
    (dolist (other '((:kind :max :input (:col 2 :type :float4))
                     (:kind :max :input (:col 3 :type :float8))
                     (:kind :max :input (:col 2 :type :float8) :aggregate-filter (:const t))
                     (:kind :max :input (:const 2 :type :int2))))
      (rove:ng (fixed-aggregate-layout columns (list first other) t)))))

(cl-spec:defproperty float-sum-retains-input-precision
    ((n (range integer -500 500)) (power (range integer -50 50)))
  (:about bind-float-sum)
  (:trials (:normal 64))
  (loop for type in '(:float4 :float8) for one in '(1f0 1d0)
        for columns = (vector (make-pg-column :type type))
        for step = (bind-float-sum type 0 (car (svref (cdr (make-fixed-heap-row-layout columns)) 0)))
        always
        (let ((expected +null+) (large (scale-float one power)))
          (dolist (value (list (- one) large (float n one) (- large)))
            (let ((tuple (form-heap-tuple (vector value) columns 1 0 0 0 1)))
              (sb-int:with-float-traps-masked (:inexact) (funcall step tuple 0))
              (funcall step tuple (vector +null+))
              (setf expected (sum-aggregate-transition expected value type))))
          (= (sql-float-bits expected type) (sql-float-bits (funcall step nil nil) type)))))

(cl-spec:defproperty bound-integers-match-scalar-transitions
    ((n (range integer -32768 32767)) (mask (range integer 0 7)))
  (:about bind-fixed-scan-step)
  (:trials (:normal 64))
  (let* ((columns (vector (make-pg-column :type :int2)
                          (make-pg-column :type :int4)
                          (make-pg-column :type :int8 :missing-value -17)))
         (inputs '((:kind :max :type :int8 :input (:col 3 :type :int8))
                   (:kind :sum :type :int8 :input (:col 1 :type :int2))
                   (:kind :count-expr :type :int8 :input (:col 2 :type :int4))
                   (:kind :min :type :int8 :input (:col 3 :type :int8))
                   (:kind :sum :type :int8 :input (:col 2 :type :int4))
                   (:kind :count :type :int8)))
         (kinds (map 'simple-vector (lambda (d) (getf d :kind)) inputs))
         (states (make-aggregate-transition-states inputs)))
    (multiple-value-bind (layout slots) (fixed-aggregate-layout columns inputs t)
      (let ((steps (map 'vector (lambda (d slot) (bind-fixed-scan-step d slot layout)) inputs slots))
            (fallback (aggregate-prefix-fallback columns (make-array 3) layout)))
        (unwind-protect
             (flet ((matches ()
                      (equalp (aggregate-transition-results states inputs nil)
                              (map 'vector (lambda (step) (funcall step nil nil)) steps))))
               (and (matches)
                    (loop for row in (list (vector +null+ +null+ +null+)
                                           (vector n (* n 65536) (ash n 48))
                                           (vector 1 2)
                                           (vector (if (logbitp 0 mask) +null+ -1)
                                                   (if (logbitp 1 mask) +null+ -2)
                                                   (if (logbitp 2 mask) +null+ 9223372036854775807)))
                          for tuple = (form-heap-tuple row (subseq columns 0 (length row)) 1 0 0 0 1)
                          for input = (if (and (= 3 (length row)) (not (find +null+ row))) 0
                                          (funcall fallback tuple 0 (length tuple)))
                          do (step-scan-aggregate-states states kinds (deform-heap-tuple tuple columns) slots)
                             (loop for step across steps do (funcall step tuple input))
                          always (matches))))
          (close-aggregate-transition-states states))))))

(cl-spec:defproperty bound-uuid-extrema-own-their-bytes
    ((index (range integer 0 15)) (low (range integer 0 127)))
  (:about bind-uuid-extreme)
  (:trials (:normal 64))
  (let* ((page (make-array 64 :element-type '(unsigned-byte 8) :initial-element 0))
         (scratch (sql-uuid-from-octets page))
         (minimum (bind-uuid-extreme :min 0 24))
         (maximum (bind-uuid-extreme :max 0 24)))
    (flet ((feed (input)
             (funcall minimum page input)
             (funcall maximum page input)))
      (feed (vector +null+))
      (and (eq (funcall minimum nil nil) +null+)
           (eq (funcall maximum nil nil) +null+)
           (progn
             ;; Tuple starts at 8 and its UUID field starts at 8 + 24.
             (fill page 128 :start 32 :end 48)
             (feed 8)
             (setf (aref page (+ 32 index)) low)
             (feed (vector (sql-uuid-from-octets page 32 scratch)))
             (setf (aref page (+ 32 index)) (- 255 low))
             (feed 8)
             ;; Both sources can be reused as soon as the transition returns.
             (fill page 0)
             (sql-uuid-from-octets page 0 scratch)
             (feed (vector +null+))
             (let ((lo (sql-uuid-bytes (funcall minimum nil nil)))
                   (hi (sql-uuid-bytes (funcall maximum nil nil))))
               (loop for i below +sql-uuid-size+
                     always (and (= (aref lo i) (if (= i index) low 128))
                                 (= (aref hi i) (if (= i index) (- 255 low) 128))))))))))

(rove:deftest bound-uuid-scan-transitions
    (unit-check-property 'bound-uuid-extrema-own-their-bytes))

(rove:deftest bound-integer-scan-transitions
    (unit-check-property 'bound-integers-match-scalar-transitions)
  ;; bigint SUM must retain its numeric transition, even beside integer counts.
  (let* ((columns (vector (make-pg-column :type :int8) (make-pg-column :type :int2)))
         (inputs '((:kind :sum :type :numeric :input (:col 1 :type :int8))
                   (:kind :count-expr :type :int8 :input (:col 2 :type :int2)))))
    (multiple-value-bind (layout slots) (fixed-aggregate-layout columns inputs t)
      (rove:ng (make-bound-aggregate-reduction nil nil columns inputs layout slots))))
  (dolist (delta '(-1 1))
    (let ((limit (if (plusp delta) 9223372036854775807 -9223372036854775808)))
      (rove:ok (signals-sqlstate-p "22003" (sum-small-integer-transition limit delta))))))

(rove:deftest float-sums-preserve-order-and-modes
    (unit-check-property 'float-sum-retains-input-precision)
  (call-with-page-publication-test
   (lambda ()
     (let* ((columns (vector (make-pg-column :attnum 1 :type :float4)
                             (make-pg-column :attnum 2 :type :float8 :missing-value -0d0)))
            (table (make-pg-class :oid 7301 :relfilenode 7301 :columns columns))
            (snapshot (make-snapshot-struct :xmin 3 :xmax 10 :curcid 1))
            (descriptors '((:kind :sum :type :float8 :input (:col 2 :type :float8))
                           (:kind :count-expr :type :int8 :input (:col 2 :type :float8))
                           (:kind :sum :type :float4 :input (:col 1 :type :float4))
                           (:kind :count :type :int8)))
            (page (page-init)))
       (labels ((append-row (row)
                  (page-add-item page (form-heap-tuple row (subseq columns 0 (length row)) +frozen-xid+ 0 0 0 0)))
                (scan ()
                  (buf-write 7301 0 page)
                  (let ((iterator (multiple-value-call #'make-bound-aggregate-reduction table snapshot columns descriptors
                                    (fixed-aggregate-layout columns descriptors)))
                        (before (sb-vm:floating-point-modes)))
                    (unwind-protect
                         (prog1 (handler-case (sql-iterator-next iterator)
                                  (pg-error (e) (pg-error-sqlstate e)))
                           (rove:ok (= before (sb-vm:floating-point-modes)))
                           (rove:ng (nth-value 1 (sql-iterator-next iterator))))
                      (close-sql-iterator iterator)))))
         (unwind-protect
              (progn
                (transaction-replace-relation 7301)
                (rove:ok (equalp (vector +null+ 0 +null+ 0) (scan)))
                (append-row #(16777216f0 -0d0))
                (append-row #(1f0))
                (append-row (vector -16777216f0 +null+))
                (let ((result (scan)))
                  (rove:ok (equalp #(0d0 2 0f0 3) result))
                  (rove:ok (minusp (float-sign (aref result 0)))))
                (dotimes (i 2) (append-row (vector most-positive-single-float 1d0)))
                (rove:ok (equal "22003" (scan))))
           (discard-transaction-replacements *backend*)))))
   :resident-limit 1))

(rove:deftest instrumented-integer-aggregates-preserve-scan-pulls
    (call-with-page-publication-test
     (lambda ()
       (let* ((columns (vector (make-pg-column :attnum 1 :type :int2)
                               (make-pg-column :attnum 2 :type :int4)
                               (make-pg-column :attnum 3 :type :text)))
              (table (make-pg-class :oid 7301 :relfilenode 7301 :columns columns :toast :unused))
              (relations (list (list :table table)))
              (scan '(:seq-scan 0 7301))
              (*current-snapshot* (make-snapshot-struct :xmin 3 :xmax 10 :xip nil :curcid 1))
              (*active-query-plan* (%make-query-plan :physical scan))
              (*query-plan-instrumentation-p* t)
              (ticks 0)
              (*statement-observation-clock* (lambda () (incf ticks)))
              (page (page-init)))
         (dolist (row (list #(1 12 "abc") (vector +null+ +null+ "missing")
                            (vector +null+ -2 "nullable prefix") #(4 9 "tail")))
           (page-add-item page (form-heap-tuple row columns +frozen-xid+ 0 0 0 0)))
         (unwind-protect
              (progn
                (transaction-replace-relation 7301)
                (buf-write 7301 0 page)
                ;; The grouped reader must copy both leading slots before
                ;; the scan reuses its row, including after a NULL fallback.
                (let* ((groups '((:col 1 :type :int2)))
                       (descriptors '((:kind :count :type :int8)
                                      (:kind :sum :type :int8 :input (:col 2 :type :int4))))
                       (metadata (make-plan-node-metadata))
                       (*query-work-memory-bytes* 1)
                       (*query-temp-file-limit-bytes* 65536))
                  (setf (gethash scan (query-plan-metadata *active-query-plan*)) metadata)
                  (let* ((input (make-sorted-aggregate-input scan relations groups descriptors))
                         (iterator (make-sorted-aggregate-iterator input groups descriptors)))
                    (unwind-protect
                         (progn
                           (dolist (expected (list #(1 1 12) #(4 1 9) (vector +null+ 2 -2)))
                             (rove:ok (equalp expected (sql-iterator-next iterator))))
                           (rove:ng (nth-value 1 (sql-iterator-next iterator)))
                           (rove:ok (= 4 (plan-node-metadata-actual-row-count metadata)))
                           (rove:ok (= 1 (plan-node-metadata-actual-loops metadata))))
                      (close-sql-iterator iterator))))
                (let* ((descriptors '((:kind :count :type :int8)
                                      (:kind :sum :type :int8 :input (:col 2 :type :int4))
                                      (:kind :count-expr :type :int8 :input (:col 2 :type :int4))))
                       (metadata (make-plan-node-metadata))
                       (*statement-resource-usage* (make-statement-resource-usage)))
                  (setf (gethash scan (query-plan-metadata *active-query-plan*)) metadata)
                  ;; TIMING ON must still measure every pull, including EOF.
                  (let ((before ticks)
                        (iterator (make-scalar-heap-reduction scan relations descriptors)))
                    (unwind-protect
                         (progn
                           (rove:ok (equalp #(4 19 3) (sql-iterator-next iterator)))
                           (rove:ng (nth-value 1 (sql-iterator-next iterator)))
                           (rove:ok (= 10 (- ticks before)))
                           (rove:ok (= 1 (plan-node-metadata-actual-loops metadata)))
                           (rove:ok (= 4 (plan-node-metadata-actual-row-count metadata)))
                           (rove:ok (= 1 (plan-node-metadata-actual-startup-time-ticks metadata)))
                           (rove:ok (= 5 (plan-node-metadata-actual-total-time-ticks metadata)))
                           (rove:ok (equalp *statement-resource-usage* (plan-node-metadata-resources metadata))))
                      (close-sql-iterator iterator)))
                  (setf metadata (make-plan-node-metadata)
                        (gethash scan (query-plan-metadata *active-query-plan*)) metadata
                        *statement-resource-usage* (make-statement-resource-usage))
                  (let ((*query-plan-instrumentation-p* :rows))
                    (let ((filtered (list :filter '(:binop ">" (:col 2 :type :int4) (:const 0 :type :int4)) scan)))
                      (rove:ng (make-scalar-heap-reduction filtered relations descriptors))
                      (let* ((*query-plan-instrumentation-p* nil)
                             (iterator (make-scalar-heap-reduction filtered relations descriptors)))
                        (unwind-protect
                             (rove:ok (equalp #(2 21 2) (sql-iterator-next iterator)))
                          (close-sql-iterator iterator))))
                    (dotimes (i 2)
                      (let ((iterator (make-scalar-heap-reduction scan relations descriptors)))
                        (unwind-protect
                             (progn
                               (rove:ok (= i (plan-node-metadata-actual-loops metadata)))
                               (rove:ok (equalp #(4 19 3) (sql-iterator-next iterator)))
                               (rove:ng (nth-value 1 (sql-iterator-next iterator)))
                               (rove:ok (= (1+ i) (plan-node-metadata-actual-loops metadata)))
                               (rove:ok (= (* 4 (1+ i)) (plan-node-metadata-actual-row-count metadata))))
                          (close-sql-iterator iterator))))
                    (rove:ok (equalp *statement-resource-usage* (plan-node-metadata-resources metadata)))
                    (rove:ok (zerop (plan-node-metadata-actual-total-time-ticks metadata)))))
                (let* ((descriptors '((:kind :sum :type :int8 :input (:col 2 :type :int4))
                                      (:kind :count :type :int8)
                                      (:kind :count-expr :type :int8 :input (:col 1 :type :int2))
                                      (:kind :min :type :int4 :input (:col 2 :type :int4))))
                       (metadata (make-plan-node-metadata))
                       (before ticks))
                  (setf (gethash scan (query-plan-metadata *active-query-plan*)) metadata)
                  (let ((iterator (make-scalar-heap-reduction scan relations descriptors)))
                    (unwind-protect
                         (progn
                           (rove:ok (equalp #(19 4 2 -2) (sql-iterator-next iterator)))
                           (rove:ng (nth-value 1 (sql-iterator-next iterator)))
                           (rove:ok (= 10 (- ticks before)))
                           (rove:ok (= 4 (plan-node-metadata-actual-row-count metadata)))
                           (rove:ok (= 1 (plan-node-metadata-actual-loops metadata))))
                      (close-sql-iterator iterator))))
                (dolist (slot '(2 1))
                  (let* ((descriptors
                           (list '(:kind :count :type :int8)
                                 '(:kind :sum :type :int8 :input (:col 2 :type :int4))
                                 (list :kind :count-expr :type :int8
                                       :input (list :col slot :type (if (= slot 1) :int2 :int4)))))
                         (metadata (make-plan-node-metadata)))
                    (when (= slot 2)
                      (let ((input (make-sorted-aggregate-input scan relations nil descriptors)))
                        (unwind-protect
                             (let ((row (sql-iterator-next input)))
                               (rove:ok (eql 12 (aref row 1)))
                               (rove:ok (eq row (sql-iterator-next input)))
                               (rove:ok (eq +null+ (aref row 1))))
                          (close-sql-iterator input))))
                    (setf (gethash scan (query-plan-metadata *active-query-plan*)) metadata)
                    (let ((iterator (make-sorted-aggregate-iterator
                                     (make-sorted-aggregate-input scan relations nil descriptors)
                                     nil descriptors)))
                      (unwind-protect
                           (progn
                             (rove:ok (equalp (if (= slot 2) #(4 19 3) #(4 19 2)) (sql-iterator-next iterator)))
                             (rove:ok (= 4 (plan-node-metadata-actual-row-count metadata)))
                             (rove:ok (= 1 (plan-node-metadata-actual-loops metadata)))
                             (rove:ok (= 5 (plan-node-metadata-actual-total-time-ticks metadata))))
                        (close-sql-iterator iterator))))))
           (discard-transaction-replacements *backend*))))
     :resident-limit 1))

(rove:deftest timed-scalar-scan-charges-empty-and-interrupted-pulls
    (call-with-page-publication-test
     (lambda ()
       (let* ((columns (vector (make-pg-column :attnum 1 :type :int4)))
              (table (make-pg-class :oid 7301 :relfilenode 7301 :columns columns))
              (snapshot (make-snapshot-struct :xmin 3 :xmax 10 :curcid 1))
              (metadata (make-plan-node-metadata))
              (*query-plan-instrumentation-p* t)
              (ticks 0)
              (*statement-observation-clock* (lambda () (incf ticks)))
              (page (page-init)))
         (flet ((stop-reading (&rest args)
                  (declare (ignore args))
                  (throw 'stop :interrupted)))
           (unwind-protect
                (progn
                  (transaction-replace-relation 7301)
                  (buf-write 7301 0 page)
                  (rove:ok (zerop (reduce-scalar-heap table snapshot #'stop-reading nil nil metadata)))
                  (rove:ok (= 1 (plan-node-metadata-actual-startup-time-ticks metadata)))
                  (page-add-item page (form-heap-tuple #(1) columns +frozen-xid+ 0 0 0 0))
                  (buf-write 7301 0 page)
                  (rove:ok (eq :interrupted
                               (catch 'stop (reduce-scalar-heap table snapshot #'stop-reading nil nil metadata))))
                  (rove:ok (= 4 ticks))
                  (rove:ok (= 2 (plan-node-metadata-actual-loops metadata)))
                  (rove:ok (= 2 (plan-node-metadata-actual-startup-time-ticks metadata)))
                  (rove:ok (= 2 (plan-node-metadata-actual-total-time-ticks metadata)))
                  (rove:ok (zerop (plan-node-metadata-actual-row-count metadata))))
             (discard-transaction-replacements *backend*)))))))

(rove:deftest scalar-aggregate-interrupt-ownership
    (dolist (scan-polls-p '(nil t))
      (let* ((*backend* (make-backend))
             (pulls 0)
             (source (make-sql-iterator
                      (lambda ()
                        (incf pulls)
                        (when scan-polls-p (check-for-interrupts))
                        (when (= pulls 1)
                          (setf (backend-cancel-pending *backend*) t)
                          (values #(1) t)))))
             (iterator (make-sorted-aggregate-iterator
                        source nil '((:kind :count :type :int8)
                                     (:kind :sum :type :int8 :input (:col 1 :type :int4)))
                        scan-polls-p)))
        (unwind-protect
             (progn
               (rove:ok (signals-sqlstate-p "57014" (sql-iterator-next iterator)))
               (rove:ok (= pulls (if scan-polls-p 2 1)))
               (rove:ok (not (backend-cancel-pending *backend*))))
          (close-sql-iterator iterator)))))

(rove:deftest scalar-aggregate-arguments-preserve-row-semantics
    (unit-check-property 'scalar-transitions-preserve-slot-order)
  (unit-check-property 'scalar-aggregate-consumes-borrowed-rows)
  (unit-check-property 'scalar-aggregate-readers-match-expression-evaluation)
  (unit-check-property 'hash-build-length-preserves-null-and-unicode)
  (rove:ok (equalp '((3 2 7 1 4))
                   (subquery-test-rows
                    "SELECT count(*), count(x), sum(x+1), min(x), max(x)
                     FROM (SELECT 1 AS x UNION ALL SELECT NULL UNION ALL SELECT 4) d")))
  (rove:ok (equalp (list (list 0 +null+))
                   (subquery-test-rows "SELECT count(*), sum(x+1) FROM (SELECT 1 AS x) d WHERE false")))
  (rove:ok (equalp '((2 2))
                   (subquery-test-rows
                    "SELECT count(*), sum(x+1) FILTER (WHERE x<10)
                     FROM (SELECT 2147483647 AS x UNION ALL SELECT 1) d")))
  (rove:ok (equalp '(("2" "02:00:00" "2 days"))
                   (subquery-test-rows
                    "SELECT avg(x::float8)::text, avg(interval '2 hours')::text,
                            sum(interval '1 day')::text
                     FROM (SELECT 1 AS x UNION ALL SELECT 3) d")))
  (dolist (case '(("count(*), sum(x+1)" "22003")
                  ("count(x/0), sum(x+1)" "22012")
                  ("sum(x+1), count(x%0)" "22003")))
    (let* ((sql (format nil "SELECT ~a FROM (SELECT 2147483647 AS x) d" (first case)))
           (condition (handler-case (subquery-test-rows sql)
                        (pg-error (error) error))))
      (rove:ok (and (typep condition 'pg-error)
                    (string= (second case) (pg-error-sqlstate condition))) sql))))

(rove:deftest basic-aggregate-nested-and-window
    (dolist (case '(("WITH q AS MATERIALIZED (SELECT avg(d.x) AS a FROM (SELECT 1 AS x UNION ALL SELECT 2) d) SELECT a::text,(a+a)::text FROM q" (("1.5000000000000000" "3.0000000000000000")))
                    ("SELECT count(d.x) OVER(), min(d.x) OVER(),max(d.x) OVER(),avg(d.x) OVER()::text FROM (SELECT 1 AS x UNION ALL SELECT 2) d LIMIT 1" ((2 1 2 "1.5000000000000000")))))
      (rove:ok (equalp (second case) (subquery-test-rows (first case))) (first case)))
  (dolist (sql '("SELECT row_number(x => 1) OVER ()"
                 "SELECT sum(DISTINCT no_such_numeric_argument()) OVER ()"
                 "SELECT sum(DISTINCT 1, 2) OVER ()"
                 "SELECT row_number(DISTINCT 1) OVER ()"))
    (let ((condition (handler-case (progn (subquery-test-rows sql) nil)
                       (pg-error (error) error))))
      (rove:ok (and condition (string= (pg-error-sqlstate condition) "42883")) sql))))

(cl-spec:defproperty numeric-text-retains-coefficient-and-scale
    ((coefficient (range integer -1000000000 1000000000))
     (scale (range integer 0 12)))
  (:about sql-numeric-input)
  (:trials (:normal 250))
  (let* ((original (make-sql-decimal coefficient scale))
         (restored (sql-numeric-input (sql-numeric-output original))))
    (and (= coefficient (sql-numeric-coefficient restored))
         (= scale (sql-numeric-scale restored)))))

(cl-spec:defproperty numeric-literal-roundtrip
    ((coefficient (range integer -1000000000 1000000000))
     (scale (range integer 1 12)))
  (:about analyze-expr)
  (:trials (:normal 250))
  (let* ((original (make-sql-decimal coefficient scale))
         (text (sql-numeric-output original))
         (actual (first (first (subquery-test-rows (format nil "SELECT (~a)::text" text))))))
    (equal text actual)))

(cl-spec:defproperty numeric-typmod-rounds-and-pads
    ((coefficient (range integer -999999 999999))
     (input-scale (range integer 0 5))
     (target-scale (range integer -2 5)))
  (:about sql-numeric-apply-typmod)
  (:trials (:normal 250))
  (let* ((input (make-sql-decimal coefficient input-scale))
         (typmod (+ 4 (logior (ash 12 16) (logand target-scale #x7ff))))
         (output (sql-numeric-apply-typmod input typmod))
         (unit (expt 10 (- target-scale)))
         (scaled (/ (sql-numeric-rational input) unit))
         (rounded (* (signum scaled) (floor (+ (abs scaled) 1/2)))))
    (and (= (sql-numeric-rational output) (* rounded unit))
         (= (sql-numeric-scale output) (max 0 target-scale)))))

(rove:deftest numeric-typmod-casts
    (dolist (case '(("SELECT 1.245::numeric(5,2)::text" "1.25")
                    ("SELECT (-1.245)::numeric(5,2)::text" "-1.25")
                    ("SELECT 1450::numeric(2,-2)::text" "1500")
                    ("SELECT 0.00123::numeric(2,4)::text" "0.0012")
                    ("SELECT 1::numeric(5,3)::text" "1.000")))
      (rove:ok (equal (list (list (second case))) (subquery-test-rows (first case))) (first case)))
  (unit-check-property 'numeric-typmod-rounds-and-pads))

(cl-spec:defproperty numeric-index-key-order
    ((left (range integer -1000000 1000000))
     (right (range integer -1000000 1000000))
     (left-scale (range integer 0 5))
     (right-scale (range integer 0 5)))
  (:about encode-index-key)
  (:trials (:normal 500))
  (let* ((a (make-sql-decimal left left-scale))
         (b (make-sql-decimal right right-scale))
         (expected (signum (compare-3way a b)))
         (actual (signum (key-compare (encode-index-key (list a) '(:numeric))
                                      (encode-index-key (list b) '(:numeric))))))
    (= expected actual)))

(rove:deftest numeric-storage-codecs
    (let* ((columns (vector (make-pg-column :name "n" :type :numeric :typmod -1)))
           (original (make-sql-decimal -120300 4))
           (tuple (form-heap-tuple (vector original) columns 1 0 0 0 1))
           (restored (aref (deform-heap-tuple tuple columns) 0)))
      (rove:ok (string= "-12.0300" (sql-numeric-output restored))))
  (unit-check-property 'numeric-index-key-order))

(rove:deftest smallint-storage-codec
    (let* ((columns (vector (make-pg-column :name "n" :type :int2 :typmod -1)))
           (tuple (form-heap-tuple (vector -32768) columns 1 0 0 0 1)))
      (rove:ok (= -32768 (aref (deform-heap-tuple tuple columns) 0)))
      (rove:ok (key< (encode-index-key (list -32768) '(:int2))
                     (encode-index-key (list 32767) '(:int2))))))

(rove:deftest float-storage-codecs
    (let* ((columns (vector (make-pg-column :type :float4) (make-pg-column :type :float8)))
           (tuple (form-heap-tuple (vector -0.0f0 1.25d0) columns 1 0 0 0 1))
           (values (deform-heap-tuple tuple columns)))
      (rove:ok (= (sb-kernel:single-float-bits (aref values 0)) (sb-kernel:single-float-bits -0.0f0)))
      (rove:ok (= 1.25d0 (aref values 1)))))

(cl-spec:defproperty heap-float-bits-match-page-words
    ((bits (range integer 0 18446744073709551615))
     (offset (range integer 0 7)))
  (:about heap-read-float8)
  (:trials (:normal 512))
  (let ((page (make-array (+ offset 8) :element-type '(unsigned-byte 8))))
    (page-set-u64 page offset bits)
    (and (= bits (sql-float-bits (heap-read-float8 page offset) :float8))
         (= (ldb (byte 32 0) bits) (sql-float-bits (heap-read-float4 page offset) :float4)))))

(rove:deftest heap-float-special-bit-patterns
    (unit-check-property 'heap-float-bits-match-page-words)
  (let* ((page (make-array 9 :element-type '(unsigned-byte 8)))
         (view (make-array 8 :element-type '(unsigned-byte 8) :displaced-to page :displaced-index-offset 1)))
    ;; Compare the direct and displaced-vector paths without arithmetic on NaNs.
    (dolist (bits '(0 1 #x8000000000000000 #x7ff0000000000000 #xfff0000000000000
                    #x7ff0000000000001 #xfff8000000000001))
      (page-set-u64 page 1 bits)
      (rove:ok (= bits (sql-float-bits (heap-read-float8 page 1) :float8)
                  (sql-float-bits (heap-read-float8 view 0) :float8))))
    (dolist (bits '(0 1 #x80000000 #x7f800000 #xff800000 #x7f800001 #xffc00001))
      (page-set-u32 page 5 bits)
      (rove:ok (= bits (sql-float-bits (heap-read-float4 page 5) :float4)
                  (sql-float-bits (heap-read-float4 view 4) :float4))))))

(rove:deftest numeric-assignment-and-statistics
    (let* ((ast (first (parse-statements "CREATE TABLE n (v numeric(5,2))")))
           (definition (first (getf ast :columns)))
           (column (make-pg-column :name "v" :type (getf definition :type)
                                   :typmod (getf definition :typmod) :attnum 1))
           (assignment (analyze-subquery-assignment (analyze-expr '(:numeric-literal "1.245") nil) column))
           (one (sql-numeric-input "1.0"))
           (same (sql-numeric-input "1.00")))
      (rove:ok (string= "1.25" (sql-numeric-output (eval-subquery-assignment assignment #()))))
      (rove:ok (string= "\"v\" numeric(5,2)" (catalog-column-definition-sql column)))
      (rove:ok (analyze-statistics-value-equal-p one same))
      (rove:ok (= (analyze-statistics-value-hash one) (analyze-statistics-value-hash same)))
      (rove:ok (equalp (encode-index-key (list one) '(:numeric))
                       (encode-index-key (list same) '(:numeric))))
      (let* ((stats (make-pg-column-statistics :most-common-values (list (cons same 0.5d0))))
             (restored (column-statistics-from-sexp (column-statistics-to-sexp stats))))
        (rove:ok (string= "1.00" (sql-numeric-output (caar (pg-column-statistics-most-common-values restored))))))))

(rove:deftest numeric-logical-row-codec
    (let* ((columns (list (list :attnum 1 :name "n" :type :numeric :typmod -1 :notnull nil)))
           (change (make-logical-change :kind :insert :database-oid 1 :relation-oid 2
                                        :relation-name "n" :columns columns
                                        :new-values (vector (sql-numeric-input "12.0300"))))
           (decoded (logical-decode-change (logical-encode-change change)))
           (value (aref (logical-change-new-values decoded) 0)))
      (rove:ok (equal columns (logical-change-columns decoded)))
      (rove:ok (string= "12.0300" (sql-numeric-output value)))
      (rove:ok (= 1700 (pgoutput-type-oid :numeric)))
      (rove:ok (string= "12.0300" (pgoutput-value-text value :numeric)))))

(cl-spec:defproperty projected-aggregate-matches-deformation
    ((n (range integer 0 260)))
  (:about make-inline-value-reader)
  (:trials (:normal 64))
  (let* ((columns (map 'vector (lambda (type) (make-pg-column :type type))
                       '(:int2 :varchar :int4 :numeric :text :float4 :float8 :uuid)))
         (values (vector 42 (make-string n :initial-element #\x) -123
                         (make-sql-decimal (- n 127) 2) "λ" -1.5f0 1.25d0
                         (sql-uuid-from-octets (make-array 16 :element-type '(unsigned-byte 8)
                                                              :initial-element (mod n 256)))))
         (tuple (form-heap-tuple values columns 1 0 0 0 1))
         (decoded (deform-heap-tuple tuple columns)))
    (loop for slot from 1 below (length columns)
          for reader = (make-inline-value-reader columns slot)
          always (multiple-value-bind (value handled)
                     (funcall reader tuple 0 (length tuple) (page-u16 tuple +heap-tuple-infomask-off+))
                   (and handled (equalp value (aref decoded slot)))))))

(rove:deftest projected-aggregate-column-layouts
    (unit-check-property 'projected-aggregate-matches-deformation)
  (let* ((columns (vector (make-pg-column :type :text)
                          (make-pg-column :type :varchar :missing-value "added")))
         (table (make-pg-class :columns columns)))
    (multiple-value-bind (reader fallback) (make-scalar-page-reader table 1 nil)
      (flet ((check (row expected canonical)
               (let* ((tuple (form-heap-tuple row (subseq columns 0 (length row)) 1 0 0 0 1))
                      (end (length tuple)))
                 (multiple-value-bind (value handled)
                     (funcall reader tuple 0 end (page-u16 tuple +heap-tuple-infomask-off+))
                   (rove:ok (eq handled canonical))
                   (rove:ok (equal expected (if handled value (funcall fallback tuple 0 end))))))))
        (dolist (n '(0 1 125 126 127 128))
          (check (vector (make-string n :initial-element #\a) "target") "target" t))
        (check (vector +null+ "target") "target" nil)
        (check (vector "first" +null+) +null+ nil)
        (check (vector "first") "added" nil)))))

(rove:deftest projected-column-respects-tuple-end
    ;; The page still contains the last byte when LIMIT excludes it.
    (let* ((columns (vector (make-pg-column :type :text) (make-pg-column :type :varchar)))
           (reader (make-inline-value-reader columns 1))
           (page (make-page))
           (start 128))
      (dolist (n '(12 180))
        (let* ((text (make-string n :initial-element #\x))
               (tuple (form-heap-tuple (vector "ab" text) columns 1 0 0 0 1))
               (end (+ start (length tuple)))
               (mask (page-u16 tuple +heap-tuple-infomask-off+)))
          (replace page tuple :start1 start)
          (multiple-value-bind (value handled) (funcall reader page start end mask)
            (rove:ok handled)
            (rove:ok (string= value text)))
          (rove:ok (rove:signals (funcall reader page start (1- end) mask) 'simple-error))))))

(cl-spec:defproperty integer-comparison-matches-numeric-order
    ((a (range integer -9223372036854775808 9223372036854775807))
     (b (range integer -9223372036854775808 9223372036854775807)))
  (:about compare-3way)
  (:trials (:normal 256))
  (and (zerop (compare-3way a a))
       (= (compare-3way a b) (sql-numeric-compare a b))
       (= (compare-3way b a) (sql-numeric-compare b a))))

(rove:deftest integer-comparison-preserves-mixed-numeric-order
    (unit-check-property 'integer-comparison-matches-numeric-order)
  (dolist (integer (list (- (ash 1 63)) most-negative-fixnum 0 most-positive-fixnum
                         (1- (ash 1 63)) (ash 1 100)))
    (dolist (other (list 0 (make-sql-decimal (* integer 10) 1) (make-sql-decimal 15 1)
                         :numeric-negative-infinity :numeric-positive-infinity :numeric-nan))
      (rove:ok (= (compare-3way integer other) (sql-numeric-compare integer other)))
      (rove:ok (= (compare-3way other integer) (sql-numeric-compare other integer))))))

(cl-spec:defproperty decimal-order-and-sum-match-rationals
    ((a (range integer -9223372036854775808 9223372036854775807))
     (b (range integer -9223372036854775808 9223372036854775807))
     (sa (range integer 0 64))
     (sb (range integer 0 64)))
  (:about sql-numeric-compare)
  (:trials (:normal 256))
  (let* ((x (if (zerop sa) a (make-sql-decimal a sa)))
         (y (make-sql-decimal b sb))
         (rx (sql-numeric-rational x))
         (ry (sql-numeric-rational y))
         (sum (sql-numeric-accumulate x y)))
    (and (= (signum (- rx ry)) (sql-numeric-compare x y))
         (= (signum (- ry rx)) (sql-numeric-compare y x))
         (= (+ rx ry) (sql-numeric-rational sum))
         (= (max sa sb) (sql-numeric-scale sum)))))

(rove:deftest decimal-alignment-preserves-display-scale
    (unit-check-property 'decimal-order-and-sum-match-rationals)
  (dolist (scale '(0 1 38 39 16383))
    (let* ((unit (expt 10 scale))
           (x (make-sql-decimal (- unit) scale)))
      (rove:ok (zerop (sql-numeric-compare x -1)))
      (rove:ok (= -1 (sql-numeric-compare (make-sql-decimal (1- (- unit)) scale) -1)))
      (rove:ok (= 1 (sql-numeric-compare (make-sql-decimal (1+ (- unit)) scale) -1)))))
  (let ((x (make-sql-decimal -12 1)) (y (make-sql-decimal 90 2)))
    (rove:ok (string= "0.30" (sql-numeric-output (sql-numeric-gcd-lcm x y nil))))
    (rove:ok (string= "3.60" (sql-numeric-output (sql-numeric-gcd-lcm y x t))))
    (rove:ok (string= "0.00" (sql-numeric-output (sql-numeric-gcd-lcm y 0 t))))))

(cl-spec:defproperty numeric-special-total-order
    ((left (range integer 0 3)) (right (range integer 0 3)))
  (:about sql-numeric-compare)
  (:trials (:normal 250))
  (let ((values (vector :numeric-negative-infinity 0 :numeric-positive-infinity :numeric-nan)))
    (= (signum (- left right))
       (signum (sql-numeric-compare (aref values left) (aref values right))))))

(rove:deftest numeric-special-values
    (dolist (case '(("SELECT 'NaN'::numeric::text" "NaN")
                    ("SELECT '-Inf'::numeric::text" "-Infinity")
                    ("SELECT ('NaN'::numeric/0)::text" "NaN")
                    ("SELECT (1.230/'Infinity'::numeric)::text" "0")
                    ("SELECT (1.230%'Infinity'::numeric)::text" "1.230")
                    ("SELECT ('Infinity'::numeric-'Infinity'::numeric)::text" "NaN")))
      (rove:ok (equal (list (list (second case))) (subquery-test-rows (first case))) (first case)))
  (rove:ok (equal '((t t t))
                  (subquery-test-rows "SELECT '-Infinity'::numeric<0, 'Infinity'::numeric<'NaN'::numeric, 'NaN'::numeric='NaN'::numeric"))))

(rove:deftest width-bucket-expressions
    (dolist (case '(("SELECT width_bucket(2,0,10,5)::text" "2")
                    ("SELECT width_bucket(8,10,0,5)::text" "2")
                    ("SELECT width_bucket(0.3::numeric,0,1,10)::text" "4")
                    ("SELECT width_bucket(0::float8,'-1e308'::float8,'1e308'::float8,10)::text" "6")
                    ("SELECT width_bucket('b'::text,ARRAY['a','b','b','c'])::text" "3")
                    ("SELECT width_bucket('b'::varchar,ARRAY['a','b'])::text" "2")
                    ("SELECT width_bucket('b'::name,ARRAY['a','b'])::text" "2")
                    ("SELECT width_bucket('b'::text,'{a,b}')::text" "2")
                    ("SELECT width_bucket('b','{a,b}')::text" "2")
                    ("SELECT (width_bucket(NULL,NULL) IS NULL)::text" "true")))
      (rove:ok (equal (list (list (second case))) (subquery-test-rows (first case))) (first case)))
  (dolist (case '(("SELECT width_bucket(1,0,1,0)" "2201G")
                  ("SELECT width_bucket(1,1,1,2)" "2201G")
                  ("SELECT width_bucket(1,0,1,2147483647)" "22003")
                  ("SELECT width_bucket('a'::text,ARRAY['a',NULL])" "22004")))
    (let ((condition (handler-case (progn (subquery-test-rows (first case)) nil)
                       (pg-error (error) error))))
      (rove:ok (and condition (string= (pg-error-sqlstate condition) (second case))) (first case)))))

(rove:deftest width-bucket-array-numeric-expressions
    (dolist (case '(("SELECT width_bucket(2, ARRAY[1,2,2,4])::text" "3")
                    ("SELECT width_bucket(2.5, ARRAY[1,2,3])::text" "2")
                    ("SELECT width_bucket(1, ARRAY[]::int4[])::text" "0")
                    ("SELECT width_bucket(2, '[0:2]={1,2,3}'::int4[])::text" "2")
                    ("SELECT ARRAY[1,2.5]::text" "{1,2.5}")
                    ("SELECT array_length('{{1,2},{3,4}}'::int4[],2)::text" "2")
                    ("SELECT '{{1,2},{3,4}}'::int4[]::text" "{{1,2},{3,4}}")))
      (rove:ok (equal (list (list (second case))) (subquery-test-rows (first case))) (first case)))
  (dolist (case '(("SELECT width_bucket(1, ARRAY[1,NULL])" "22004")
                  ("SELECT width_bucket(1, '{{1,2},{3,4}}'::int4[])" "2202E")))
    (let ((condition (handler-case (progn (subquery-test-rows (first case)) nil)
                       (pg-error (error) error))))
      (rove:ok (and condition (string= (pg-error-sqlstate condition) (second case))) (first case)))))

(rove:deftest width-bucket-array-scalar-expressions
    (dolist (case '(("SELECT width_bucket(true, ARRAY[false,true])::text" "2")
                    ("SELECT width_bucket('b'::varchar, '{a,b,c}'::varchar[])::text" "2")
                    ("SELECT width_bucket(NULL::name, ARRAY['a'::name])::text" nil)
                    ("SELECT width_bucket('2020-01-02'::date, ARRAY['2020-01-01'::date,'2020-01-02'::date])::text" "2")
                    ("SELECT width_bucket('12:00'::time, ARRAY['09:00'::time,'12:00'::time])::text" "2")
                    ("SELECT width_bucket('0/10'::pg_lsn, ARRAY['0/01'::pg_lsn,'0/10'::pg_lsn])::text" "2")
                    ("SELECT width_bucket(2::oid, ARRAY[1,2,3])::text" "2")
                    ("SELECT width_bucket(2, '1 2 3'::int2vector)::text" "2")
                    ("SELECT '1 2'::int2vector::int2[]::text" "[0:1]={1,2}")
                    ("SELECT '1 2'::int2vector::int4[]::text" "[0:1]={1,2}")
                    ("SELECT ARRAY[1,2]::int2vector::int2[]::text" "{1,2}")
                    ("SELECT ARRAY[1,2]::int2vector::text" "1 2")
                    ("SELECT (ARRAY[1,2]::int2vector = '1 2'::int2vector)::text" "false")
                    ("SELECT (ARRAY[1,2]::int2vector > '1 2'::int2vector)::text" "true")
                    ("SELECT (ARRAY[]::int2vector = ''::int2vector)::text" "false")
                    ("SELECT width_bucket('12:00+00'::timetz, ARRAY['09:00+00'::timetz,'12:00+00'::timetz])::text" "1")
                    ("SELECT width_bucket('2020-01-02'::timestamp, ARRAY['2020-01-01'::timestamp,'2020-01-02'::timestamp])::text" "2")
                    ("SELECT width_bucket('2020-01-02 00:00+00'::timestamptz, ARRAY['2020-01-01 00:00+00'::timestamptz,'2020-01-02 00:00+00'::timestamptz])::text" "2")
                    ("SELECT width_bucket('2 days'::interval, ARRAY['1 day'::interval,'2 days'::interval])::text" "2")
                    ("SELECT width_bucket(B'10', ARRAY[B'01',B'10'])::text" "2")
                    ("SELECT ARRAY[false,true]::text" "{f,t}")))
      (rove:ok (equal (list (list (or (second case) +null+))) (subquery-test-rows (first case))) (first case))))

(rove:deftest width-bucket-array-polymorphic-types
    (dolist (case '(("SELECT width_bucket(NULL::int2vector,NULL)" :null)
                    ("SELECT width_bucket('1 2'::int2vector,NULL)" :null)
                    ("SELECT width_bucket('1 2'::int2vector,ARRAY['1 2'::int2vector,'3 4'::int2vector])" 1)
                    ("SELECT width_bucket('1 2'::int2vector,'{\"1 2\",\"3 4\"}')" 1)
                    ("SELECT width_bucket('1 2'::int2vector,ARRAY[]::int2vector[])" 0)
                    ("SELECT ARRAY['1 2'::int2vector,'3 4'::int2vector]::text" "{\"1 2\",\"3 4\"}")
                    ("SELECT '{\"1 2\",\"3 4\"}'::int2vector[]::text" "{\"1 2\",\"3 4\"}")))
      (rove:ok (equalp (subquery-test-expected (list (list (second case))))
                       (subquery-test-rows (first case)))
               (first case)))
  (dolist (type +sql-array-types+)
    (let* ((argument (list :col 0 :type (cdr type)))
           (sql (format nil "SELECT width_bucket(NULL::~a,NULL)"
                        (typed-arg-name argument)))
           (condition (handler-case (progn (subquery-test-rows sql) nil)
                        (pg-error (error) error))))
      (rove:ok (and condition
                    (equal (pg-error-sqlstate condition) "42704")
                    (equal (pg-error-message condition)
                           (format nil "could not find array type for data type ~a"
                                   (typed-arg-name argument)))
                    (null (pg-error-detail condition))
                    (null (pg-error-hint condition)))
               sql))))

(rove:deftest width-bucket-compatible-string-order
    (let ((prefix (make-string 63 :initial-element #\a)))
      (dolist (case '(("name" "text" "1")
                      ("name" "varchar" "1")
                      ("text" "name" "1")
                      ("varchar" "name" "1")
                      ("text" "text" "0")
                      ("varchar" "text" "0")))
        (let ((sql (format nil
                           "SELECT width_bucket('~a'::~a, ARRAY['~ab'::~a])::text"
                           prefix (first case) prefix (second case))))
          (rove:ok (equal (list (list (third case))) (subquery-test-rows sql)) sql)))
      (dolist (case '(("name" "1") ("text" "0")))
        (let ((sql (format nil "SELECT width_bucket('~a'::~a, '{~ab}')::text"
                           prefix (first case) prefix)))
          (rove:ok (equal (list (list (second case))) (subquery-test-rows sql)) sql)))))

(rove:deftest temporal-array-sort-and-group-spill
    (let* ((directory (merge-pathnames
                       (format nil "pg-array-spill-~d-~d/" (sb-posix:getpid) (random 1000000))
                       (uiop:temporary-directory)))
           (*query-temp-directory* directory)
           (*query-work-memory-bytes* 128))
      (ensure-directories-exist directory)
      (unwind-protect
           (progn
             (rove:ok (equal (subquery-test-rows
                              "SELECT x::text,count(*)::text FROM (SELECT ARRAY['2 days'::interval] AS x UNION ALL SELECT ARRAY['1 day'::interval] UNION ALL SELECT ARRAY['1 day'::interval]) q GROUP BY x ORDER BY x")
                             '(("{\"1 day\"}" "2") ("{\"2 days\"}" "1"))))
             (rove:ok (equal (subquery-test-rows
                              "SELECT x::text,count(*)::text FROM (SELECT ARRAY['13:00+00'::timetz] AS x UNION ALL SELECT ARRAY['12:00+00'::timetz] UNION ALL SELECT ARRAY['12:00+00'::timetz]) q GROUP BY x ORDER BY x")
                             '(("{12:00:00+00}" "2") ("{13:00:00+00}" "1"))))
             (rove:ok (null (uiop:directory-files directory))))
        (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(rove:deftest numeric-basic-functions
    (dolist (case '(("SELECT abs(ALL -3)::text" "3")
                    ("SELECT abs(-12.030)::text" "12.030")
                    ("SELECT numeric_abs('-Infinity'::numeric)::text" "Infinity")
                    ("SELECT sign('-Infinity'::numeric)::text" "-1")
                    ("SELECT round(-1.25::numeric,1)::text" "-1.3")
                    ("SELECT round(1450::numeric,-2)::text" "1500")
                    ("SELECT trunc(-1.29::numeric,1)::text" "-1.2")
                    ("SELECT ceil(-1.2::numeric)::text" "-1")
                    ("SELECT ceiling(1.2::numeric)::text" "2")
                    ("SELECT floor(-1.2::numeric)::text" "-2")
                    ("SELECT round('NaN'::numeric)::text" "NaN")
                    ("SELECT abs((-3)::integer)::text" "3")
                    ("SELECT round(2.5::float8)::text" "2")
                    ("SELECT round(3.5::float8)::text" "4")
                    ("SELECT trunc((-1.9)::float8)::text" "-1")
                    ("SELECT sign('NaN'::float8)::text" "0")))
      (rove:ok (equal (list (list (second case))) (subquery-test-rows (first case))) (first case))))

(rove:deftest float-catalog-aliases
    (dolist (case '(("SELECT float4abs('-2.5')::text" "2.5")
                    ("SELECT float8abs(-2)::text" "2")
                    ("SELECT dround(2.5)::text" "2")
                    ("SELECT dtrunc(-1.9)::text" "-1")
                    ("SELECT dsqrt(9)::text" "3")
                    ("SELECT dexp(0)::text" "1")
                    ("SELECT dlog1(1)::text" "0")
                    ("SELECT dlog10(100)::text" "2")))
      (rove:ok (equal (list (list (second case))) (subquery-test-rows (first case)))
               (first case)))
  (rove:ok (equal (list (list +null+)) (subquery-test-rows "SELECT dsqrt(NULL)")))
  (dolist (case '(("SELECT float4abs(1::float8)" "42883")
                  ("SELECT dsqrt(true)" "42883")
                  ("SELECT dsqrt(-1)" "2201F")
                  ("SELECT dlog1(0)" "2201E")
                  ("SELECT DISTINCT dround(x) FROM (SELECT 1 AS x UNION ALL SELECT 2) t ORDER BY round(x)" "42P10")
                  ("SELECT DISTINCT round(x) FROM (SELECT 1 AS x UNION ALL SELECT 2) t ORDER BY dround(x)" "42P10")))
    (let ((condition (handler-case (progn (subquery-test-rows (first case)) nil)
                       (pg-error (error) error))))
      (rove:ok (and condition (string= (pg-error-sqlstate condition) (second case)))
               (first case)))))

(rove:deftest numeric-basic-function-errors
    (dolist (case '(("SELECT sin(1 ORDER BY 1 USING OPERATOR(<))" "42809" "ORDER BY specified, but sin is not an aggregate function")
                    ("SELECT sin(1 ORDER BY 1 USING OPERATOR(a.b.<))" "42809" "ORDER BY specified, but sin is not an aggregate function")
                    ("SELECT width_bucket(DISTINCT ARRAY[1], NULL)" "42809" "DISTINCT specified, but width_bucket is not an aggregate function")
                    ("SELECT sin(1 ORDER BY 1 USING OPERATOR(pg_catalog.<))" "42809" "ORDER BY specified, but sin is not an aggregate function")
                    ("SELECT sin(1 ORDER BY 1 NULLS FIRST)" "42809" "ORDER BY specified, but sin is not an aggregate function")
                    ("SELECT sin(1 ORDER BY 1 USING <)" "42809" "ORDER BY specified, but sin is not an aggregate function")
                    ("SELECT sin(DISTINCT 'bad')" "42809" "DISTINCT specified, but sin is not an aggregate function")
                    ("SELECT sin('bad' ORDER BY 1)" "42809" "ORDER BY specified, but sin is not an aggregate function")
                    ("SELECT trunc(DISTINCT 'bad')" "42725" "function trunc(unknown) is not unique")
                    ("SELECT sum(DISTINCT 1) OVER ()" "0A000" "DISTINCT is not implemented for window functions")
                    ("SELECT sum(1 ORDER BY 1) OVER ()" "0A000" "aggregate ORDER BY is not implemented for window functions")
                    ("SELECT abs(DISTINCT NULL) OVER ()" "42809" "DISTINCT specified, but abs is not an aggregate function")
                    ("SELECT abs(DISTINCT NULL)" "42809" "DISTINCT specified, but abs is not an aggregate function")
                    ("SELECT abs(NULL ORDER BY NULL)" "42809" "ORDER BY specified, but abs is not an aggregate function")
                    ("SELECT abs(DISTINCT NULL ORDER BY NULL)" "42809" "DISTINCT specified, but abs is not an aggregate function")
                    ("SELECT abs(DISTINCT 1, 2)" "42883" "function abs(integer, integer) does not exist")
                    ("SELECT abs('-9223372036854775808'::bigint)"
                     "22003" "bigint out of range")
                    ("SELECT round(1::float8, 2)"
                     "42883" "function round(double precision, integer) does not exist")))
      (let ((condition (handler-case (progn (subquery-test-rows (first case)) nil)
                         (pg-error (error) error))))
        (rove:ok (and condition
                      (string= (pg-error-sqlstate condition) (second case))
                      (string= (pg-error-message condition) (third case)))
                 (first case)))))

(rove:deftest numeric-named-argument-errors
    (dolist (case '(("SELECT round(x => 1::numeric)" "42883"
                     "function round(x => numeric) does not exist")
                    ("SELECT round(1::numeric, x => 2)" "42883"
                     "function round(numeric, x => integer) does not exist")
                    ("SELECT round(x => NULL, y => '2')" "42883"
                     "function round(x => unknown, y => unknown) does not exist")
                    ("SELECT round(x => 1, 2)" "42601"
                     "positional argument cannot follow named argument")
                    ("SELECT round(x => 1, x => 2)" "42601"
                     "argument name \"x\" used more than once")
                    ("SELECT round(x => no_such_numeric_argument(), 2)" "42883"
                     "function no_such_numeric_argument() does not exist")
                    ("SELECT round(x => 1, x => no_such_numeric_argument())" "42883"
                     "function no_such_numeric_argument() does not exist")
                    ("SELECT numeric_abs(x => 1)" "42883"
                     "function numeric_abs(x => integer) does not exist")
                    ("SELECT numeric_add(1, x => 2)" "42883"
                     "function numeric_add(integer, x => integer) does not exist")
                    ("SELECT int4mod(1, x => 2)" "42883"
                     "function int4mod(integer, x => integer) does not exist")
                    ("SELECT atan2(1, x => 2)" "42883"
                     "function atan2(integer, x => integer) does not exist")
                    ("SELECT pi(x => 1)" "42883"
                     "function pi(x => integer) does not exist")
                    ("SELECT width_bucket(1, x => ARRAY[1,2])" "42883"
                     "function width_bucket(integer, x => integer[]) does not exist")
                    ("SELECT dsqrt(x => '4')" "42883"
                     "function dsqrt(x => unknown) does not exist")
                    ("SELECT pg_catalog.round(x => 1)" "42883"
                     "function pg_catalog.round(x => integer) does not exist")
                    ("SELECT pg_catalog.int4and(1, x => 2)" "42883"
                     "function pg_catalog.int4and(integer, x => integer) does not exist")))
      (let ((condition (handler-case (progn (subquery-test-rows (first case)) nil)
                         (pg-error (error) error))))
        (rove:ok (and condition
                      (string= (pg-error-sqlstate condition) (second case))
                      (string= (pg-error-message condition) (third case)))
                 (first case)))))

(rove:deftest numeric-named-argument-details
    (dolist (case '(("SELECT pi(x => 1)" "count")
                    ("SELECT round(x => 1, y => 2, z => 3)" "count")
                    ("SELECT width_bucket(x => 1)" "count")
                    ("SELECT numeric_add(x => 1)" "count")
                    ("SELECT pg_catalog.round(x => 1)" "names")
                    ("SELECT round(1, x => '2')" "names")
                    ("SELECT width_bucket(1, x => ARRAY[1,2])" "names")
                    ("SELECT atan2(1, x => 2)" "names")
                    ("SELECT int4mod(1, x => 2)" "names")))
      (let ((condition (handler-case (progn (subquery-test-rows (first case)) nil)
                         (pg-error (error) error)))
            (detail (if (string= (second case) "count")
                        "No function of that name accepts the given number of arguments."
                        "No function of that name accepts the given argument names.")))
        (rove:ok (and condition (string= (pg-error-sqlstate condition) "42883")
                      (equal (pg-error-detail condition) detail))
                 (first case)))))

(cl-spec:defproperty numeric-sqrt-perfect-squares
    ((root (range integer 0 1000000))
     (scale (range integer 0 5)))
  (:about sql-numeric-sqrt)
  (:trials (:normal 250))
  (let* ((input (make-sql-decimal (* root root) (* 2 scale)))
         (result (sql-numeric-sqrt input)))
    (= (sql-numeric-rational result) (/ root (expt 10 scale)))))

(cl-spec:defproperty numeric-sqrt-rounding-bound
    ((coefficient (range integer 1 1000000000))
     (scale (range integer 0 9)))
  (:about sql-numeric-sqrt)
  (:trials (:normal 500))
  (let* ((input (make-sql-decimal coefficient scale))
         (result (sql-numeric-sqrt input))
         (value (sql-numeric-rational result))
         (half-unit (/ 1 (* 2 (expt 10 (sql-numeric-scale result)))))
         (original (sql-numeric-rational input)))
    (and (<= (expt (max 0 (- value half-unit)) 2) original)
         (< original (expt (+ value half-unit) 2)))))

(rove:deftest numeric-sqrt-rounding-property
    (unit-check-property 'numeric-sqrt-rounding-bound))

(rove:deftest float-trigonometric-expressions
    (dolist (case '(("SELECT sind(30)::text" "0.5")
                    ("SELECT cosd(60)::text" "0.5")
                    ("SELECT sind(180)::text" "0")
                    ("SELECT cosd(180)::text" "-1")
                    ("SELECT tand(45)::text" "1")
                    ("SELECT cotd(45)::text" "1")
                    ("SELECT asind(0.5)::text" "30")
                    ("SELECT acosd(-0.5)::text" "120")
                    ("SELECT atand(1)::text" "45")
                    ("SELECT atan2d(1, -1)::text" "135")
                    ("SELECT cbrt(-8)::text" "-2")
                    ("SELECT dcbrt(-8)::text" "-2")
                    ("SELECT tanh('Infinity'::float8)::text" "1")
                    ("SELECT sinh(1000)::text" "Infinity")
                    ("SELECT cot(0)::text" "Infinity")
                    ("SELECT tand(90)::text" "Infinity")
                    ("SELECT sin('NaN'::float8)::text" "NaN")))
      (rove:ok (equal (list (list (second case))) (subquery-test-rows (first case)))
               (first case)))
  (rove:ok (equal (list (list +null+)) (subquery-test-rows "SELECT sin(NULL)")))
  (rove:ok (not (analyzed-expression-volatile-p (list :func "sin" nil :type :float8)))))

(rove:deftest integer-bitwise-operators
    (dolist (case '(("SELECT (5 & 3)::text" "1")
                    ("SELECT (5 | 2 # 3)::text" "4")
                    ("SELECT (1 << 31)::text" "-2147483648")
                    ("SELECT (-8 >> 2)::text" "-2")
                    ("SELECT (~ 0::int2)::text" "-1")
                    ("SELECT int8xor(7, 3)::text" "4")
                    ("SELECT int2shl(1::int2, 15)::text" "-32768")
                    ("SELECT (@ -2 + 1)::text" "1")
                    ("SELECT (|/ 9)::text" "3")
                    ("SELECT (||/ 8)::text" "2")))
      (rove:ok (equal (list (list (second case))) (subquery-test-rows (first case)))
               (first case))))

(rove:deftest numeric-prefix-operator-errors
    (dolist (operator '("@" "|/" "||/"))
      (let* ((sql (format nil "SELECT ~a NULL" operator))
             (expression (analyze-expr
                          (getf (first (getf (first (parse-statements sql)) :targets)) :expr) nil)))
        (rove:ok (and (eq (expr-type expression) :float8)
                      (eq (eval-expr expression nil) +null+)) sql)))
  (dolist (case '(("SELECT @ (-4)::numeric" :numeric "4")
                  ("SELECT |/ 4::numeric" :float8 "2")
                  ("SELECT ||/ 8::numeric" :float8 "2")))
    (let* ((expression (analyze-expr
                        (getf (first (getf (first (parse-statements (first case))) :targets)) :expr) nil)))
      (rove:ok (and (eq (expr-type expression) (second case))
                    (equal (value->text (eval-expr expression nil) (expr-type expression))
                           (third case)))
               (first case))))
  (let ((condition (handler-case
                       (progn (subquery-test-rows "SELECT |/ (-1)::numeric") nil)
                     (pg-error (error) error))))
    (rove:ok (and condition (equal (pg-error-sqlstate condition) "2201F"))))
  (dolist (operator '("@" "|/" "||/"))
    (dolist (case '(("true" "boolean") ("'x'::text" "text")
                    ("NULL::text" "text") ("ARRAY[1]" "integer[]")
                    ("'1'::oid" "oid")))
      (let* ((sql (format nil "SELECT ~a ~a" operator (first case)))
             (condition (handler-case (progn (subquery-test-rows sql) nil)
                          (pg-error (error) error))))
        (rove:ok (and condition
                      (equal (pg-error-sqlstate condition) "42883")
                      (equal (pg-error-message condition)
                             (format nil "operator does not exist: ~a ~a" operator (second case)))
                      (equal (pg-error-detail condition)
                             "No operator of that name accepts the given argument type.")
                      (equal (pg-error-hint condition)
                             "You might need to add an explicit type cast."))
                 sql)))
    ;; Operand analysis and unknown input coercion retain their own errors.
    (dolist (case '(("missing_prefix_operand" "42703")
                    ("'bad'::integer" "22P02") ("'bad'" "22P02")))
      (let* ((sql (format nil "SELECT ~a ~a" operator (first case)))
             (condition (handler-case (progn (subquery-test-rows sql) nil)
                          (pg-error (error) error))))
        (rove:ok (and condition (equal (pg-error-sqlstate condition) (second case))) sql)))))

(rove:deftest bitwise-operator-resolution-errors
    (dolist (operator '("<<" ">>"))
      (dolist (case '(("1::smallint" "42725" "smallint")
                      ("1::bigint" "42883" "bigint")))
        (let* ((sql (format nil "SELECT '1' ~a ~a" operator (first case)))
               (condition (handler-case (progn (subquery-test-rows sql) nil)
                            (pg-error (error) error))))
          (rove:ok (and condition
                        (equal (pg-error-sqlstate condition) (second case))
                        (equal (pg-error-message condition)
                               (format nil "~a: unknown ~a ~a"
                                       (if (equal (second case) "42725")
                                           "operator is not unique" "operator does not exist")
                                       operator (third case)))) sql)))
      (let* ((sql (format nil "SELECT '1' ~a 1::integer" operator))
             (expression (analyze-expr
                          (getf (first (getf (first (parse-statements sql)) :targets)) :expr) nil)))
        (rove:ok (and (eq (expr-type expression) :int4)
                      (= (eval-expr expression nil) (if (equal operator "<<") 2 0))) sql)))
  (dolist (case '(("SELECT ~ true" "42883" "~ boolean" t)
                  ("SELECT ~ '1'" "42725" "~ unknown" t)
                  ("SELECT ~ NULL" "42725" "~ unknown" t)))
    (let ((condition (handler-case (progn (subquery-test-rows (first case)) nil)
                       (pg-error (error) error))))
      (rove:ok (and condition
                    (equal (pg-error-sqlstate condition) (second case))
                    (equal (pg-error-message condition)
                           (concatenate 'string
                                        (if (equal (second case) "42725")
                                            "operator is not unique: " "operator does not exist: ")
                                        (third case)))
                    (equal (pg-error-detail condition)
                           (if (equal (second case) "42725")
                               "Could not choose a best candidate operator."
                               "No operator of that name accepts the given argument type."))
                    (equal (pg-error-hint condition)
                           (if (equal (second case) "42725")
                               "You might need to add explicit type casts."
                               "You might need to add an explicit type cast.")))
               (first case))))
  (dolist (operator '("&" "|" "#" "<<" ">>"))
    (dolist (case '(("true" "1" "42883" "boolean" "integer")
                    ("'1'" "true" "42883" "unknown" "boolean")
                    ("'1'" "'2'" "42725" "unknown" "unknown")))
      (let* ((sql (format nil "SELECT ~a ~a ~a" (first case) operator (second case)))
             (condition (handler-case (progn (subquery-test-rows sql) nil)
                          (pg-error (error) error))))
        (rove:ok (and condition
                      (equal (pg-error-sqlstate condition) (third case))
                      (equal (pg-error-message condition)
                             (format nil "~a~a ~a ~a"
                                     (if (equal (third case) "42725")
                                         "operator is not unique: " "operator does not exist: ")
                                     (fourth case) operator (fifth case)))
                      (equal (pg-error-detail condition)
                             (if (equal (third case) "42725")
                                 "Could not choose a best candidate operator."
                                 "No operator of that name accepts the given argument types."))
                      (equal (pg-error-hint condition)
                             "You might need to add explicit type casts."))
                 sql)))))

(rove:deftest numeric-sqrt-expressions
    (dolist (case '(("SELECT sqrt(2::numeric)::text" "1.414213562373095")
                    ("SELECT sqrt(4.00::numeric)::text" "2.000000000000000")
                    ("SELECT sqrt('Infinity'::numeric)::text" "Infinity")
                    ("SELECT sqrt('NaN'::numeric)::text" "NaN")
                    ("SELECT sqrt(4::float8)::text" "2")))
      (rove:ok (equal (list (list (second case))) (subquery-test-rows (first case))) (first case)))
  (unit-check-property 'numeric-sqrt-perfect-squares))

(cl-spec:defproperty numeric-exp-zero-scale
    ((scale (range integer 0 32)))
  (:about sql-numeric-exp)
  (:trials (:normal 100))
  (let ((result (sql-numeric-exp (make-sql-decimal 0 scale))))
    (and (= (sql-numeric-rational result) 1)
         (= (sql-numeric-scale result) (max 16 scale)))))

(cl-spec:defproperty numeric-exp-reciprocal
    ((coefficient (range integer -5000 5000)))
  (:about sql-numeric-exp)
  (:trials (:normal 150))
  (let* ((input (make-sql-decimal coefficient 3))
         (positive (sql-numeric-rational (sql-numeric-exp input)))
         (negative (sql-numeric-rational (sql-numeric-exp (sql-numeric-negate input)))))
    (< (abs (- (* positive negative) 1)) 1/10000000000000)))

(rove:deftest numeric-exp-reciprocal-property
    (unit-check-property 'numeric-exp-reciprocal))

(rove:deftest numeric-exp-expressions
    (dolist (case '(("SELECT exp(0::numeric)::text" "1.0000000000000000")
                    ("SELECT exp(1::numeric)::text" "2.7182818284590452")
                    ("SELECT exp((-1)::numeric)::text" "0.3678794411714423")
                    ("SELECT exp('-Infinity'::numeric)::text" "0")
                    ("SELECT exp('Infinity'::numeric)::text" "Infinity")
                    ("SELECT exp('NaN'::numeric)::text" "NaN")
                    ("SELECT exp(0::float8)::text" "1")))
      (rove:ok (equal (list (list (second case))) (subquery-test-rows (first case))) (first case)))
  (unit-check-property 'numeric-exp-zero-scale))

(cl-spec:defproperty numeric-ln-one
    ((scale (range integer 0 32)))
  (:about sql-numeric-ln)
  (:trials (:normal 100))
  (let ((result (sql-numeric-ln (make-sql-decimal (expt 10 scale) scale))))
    (and (zerop (sql-numeric-rational result))
         (= (sql-numeric-scale result) (max 16 scale)))))

(cl-spec:defproperty numeric-ln-exp-inverse
    ((coefficient (range integer -2000 2000)))
  (:about sql-numeric-ln)
  (:trials (:normal 150))
  (let* ((input (make-sql-decimal coefficient 3))
         (result (sql-numeric-ln (sql-numeric-exp input))))
    (< (abs (- (sql-numeric-rational result) (sql-numeric-rational input)))
       1/10000000000000)))

(rove:deftest numeric-ln-inverse-property
    (unit-check-property 'numeric-ln-exp-inverse))

(rove:deftest numeric-ln-expressions
    (dolist (case '(("SELECT ln(1::numeric)::text" "0.0000000000000000")
                    ("SELECT ln(2::numeric)::text" "0.6931471805599453")
                    ("SELECT ln('Infinity'::numeric)::text" "Infinity")
                    ("SELECT ln('NaN'::numeric)::text" "NaN")
                    ("SELECT ln(1::float8)::text" "0")))
      (rove:ok (equal (list (list (second case))) (subquery-test-rows (first case))) (first case)))
  (unit-check-property 'numeric-ln-one))

(rove:deftest numeric-log-expressions
    (dolist (case '(("SELECT log(100::numeric)::text" "2.0000000000000000")
                    ("SELECT log(2::numeric,8::numeric)::text" "3.0000000000000000")
                    ("SELECT log10(1000::numeric)::text" "3.0000000000000000")
                    ("SELECT log(100::float8)::text" "2")
                    ("SELECT log(2::numeric,'Infinity'::numeric)::text" "Infinity")))
      (rove:ok (equal (list (list (second case))) (subquery-test-rows (first case))) (first case))))

(cl-spec:defproperty numeric-power-small-integers
    ((base (range integer -10 10))
     (exponent (range integer 0 8)))
  (:about sql-numeric-power)
  (:trials (:normal 250))
  (= (sql-numeric-rational (sql-numeric-power base exponent))
     (expt base exponent)))

(rove:deftest numeric-power-expressions
    (dolist (case '(("SELECT (2^3)::text" "8")
                    ("SELECT (2^3^2)::text" "64")
                    ("SELECT power(2::numeric,3::numeric)::text" "8.0000000000000000")
                    ("SELECT pow(9::numeric,0.5::numeric)::text" "3.0000000000000000")
                    ("SELECT power('NaN'::numeric,0::numeric)::text" "1")
                    ("SELECT power(1::numeric,'NaN'::numeric)::text" "1")))
      (rove:ok (equal (list (list (second case))) (subquery-test-rows (first case))) (first case)))
  (unit-check-property 'numeric-power-small-integers))

(cl-spec:defproperty power-operator-resolution-diagnostic-fields
    ((invalid (member "true" "'x'::text" "NULL::text" "1::oid" "ARRAY[1]"))
     (invalid-left (member nil t))
     (other (member "2" "'bad'" "NULL")))
  (:about analyze-binop-expression)
  (:trials (:normal 50))
  (let* ((left (if invalid-left invalid other))
         (right (if invalid-left other invalid))
         (sql (format nil "SELECT ~a ^ ~a" left right))
         (statement (first (parse-statements sql)))
         (raw (getf (first (getf statement :targets)) :expr))
         (arguments (list (analyze-expr (third raw) nil)
                          (analyze-expr (fourth raw) nil)))
         (condition (handler-case (progn (subquery-test-rows sql) nil)
                      (pg-error (error) error))))
    (and condition
         (equal (pg-error-sqlstate condition) "42883")
         (equal (pg-error-message condition)
                (format nil "operator does not exist: ~a ^ ~a"
                        (if (in-unknown-constant-p (first arguments))
                            "unknown" (typed-arg-name (first arguments)))
                        (if (in-unknown-constant-p (second arguments))
                            "unknown" (typed-arg-name (second arguments)))))
         (equal (pg-error-detail condition)
                "No operator of that name accepts the given argument types.")
         (equal (pg-error-hint condition)
                "You might need to add explicit type casts."))))

(rove:deftest power-operator-resolution-diagnostics
    (unit-check-property 'power-operator-resolution-diagnostic-fields)
  ;; Analyze operands first; coerce unknowns only after a candidate resolves.
  (dolist (case '(("SELECT missing_power_operand ^ true" "42703"
                   "column \"missing_power_operand\" does not exist")
                  ("SELECT 'bad'::numeric ^ true" "22P02"
                   "invalid input syntax for type numeric: \"bad\"")
                  ("SELECT 'bad' ^ '2'" "22P02"
                   "invalid input syntax for type double precision: \"bad\"")
                  ("SELECT 0 ^ (-1)" "2201F"
                   "zero raised to a negative power is undefined")))
    (let ((condition (handler-case (progn (subquery-test-rows (first case)) nil)
                       (pg-error (error) error))))
      (rove:ok (and condition
                    (equal (pg-error-sqlstate condition) (second case))
                    (equal (pg-error-message condition) (third case)))
               (first case))))
  (dolist (sql '("SELECT DISTINCT x ^ 2 FROM (SELECT 4 AS x) s ORDER BY power(x,2)"
                 "SELECT DISTINCT power(x,2) FROM (SELECT 4 AS x) s ORDER BY x ^ 2"))
    (let ((condition (handler-case (progn (subquery-test-rows sql) nil)
                       (pg-error (error) error))))
      (rove:ok (and condition (equal (pg-error-sqlstate condition) "42P10")) sql))))

(cl-spec:defproperty trunc-unknown-resolution-ambiguity
    ((argument (member "'2'" "'bad'" "NULL"))
     (qualified (member nil t)))
  (:about analyze-basic-numeric-function)
  (:trials (:normal 20))
  (let* ((name (if qualified "pg_catalog.trunc" "trunc"))
         (sql (format nil "SELECT ~a(~a)" name argument))
         (condition (handler-case (progn (subquery-test-rows sql) nil)
                      (pg-error (error) error))))
    (and condition
         (equal (pg-error-sqlstate condition) "42725")
         (equal (pg-error-message condition)
                (format nil "function ~a(unknown) is not unique" name))
         (equal (pg-error-detail condition) "Could not choose a best candidate function.")
         (equal (pg-error-hint condition) "You might need to add explicit type casts."))))

(rove:deftest trunc-unknown-resolution
    (unit-check-property 'trunc-unknown-resolution-ambiguity)
  (dolist (case '(("SELECT trunc('2',1)::text" "2.0")
                  ("SELECT trunc('2'::float8)::text" "2")
                  ("SELECT trunc('2'::numeric)::text" "2")
                  ("SELECT round('2')::text" "2")))
    (rove:ok (equal (subquery-test-rows (first case)) (list (list (second case))))
             (first case))))

(cl-spec:defproperty numeric-trim-scale-preserves-value
    ((coefficient (range integer -10000000 10000000))
     (scale (range integer 0 10)))
  (:about sql-numeric-trim-scale)
  (:trials (:normal 250))
  (let* ((input (make-sql-decimal coefficient scale))
         (trimmed (sql-numeric-trim-scale input)))
    (and (= (sql-numeric-rational input) (sql-numeric-rational trimmed))
         (<= (sql-numeric-scale trimmed) scale)
         (or (zerop (sql-numeric-scale trimmed))
             (not (zerop (mod (sql-numeric-coefficient trimmed) 10)))))))

(rove:deftest numeric-scale-functions
    (dolist (case '(("SELECT scale(1.2300::numeric)::text" "4")
                    ("SELECT min_scale(1.2300::numeric)::text" "2")
                    ("SELECT trim_scale(1.2300::numeric)::text" "1.23")
                    ("SELECT min_scale(0.0000::numeric)::text" "0")
                    ("SELECT trim_scale(12.000::numeric)::text" "12")
                    ("SELECT trim_scale('NaN'::numeric)::text" "NaN")))
      (rove:ok (equal (list (list (second case))) (subquery-test-rows (first case))) (first case)))
  (unit-check-property 'numeric-trim-scale-preserves-value))

(cl-spec:defproperty numeric-div-rem-identity
    ((left (range integer -1000000 1000000))
     (right (range integer 1 10000)))
  (:about sql-numeric-div-trunc)
  (:trials (:normal 250))
  (let ((quotient (sql-numeric-div-trunc left right))
        (remainder (sql-numeric-arithmetic "%" left right)))
    (= left (+ (* (sql-numeric-rational quotient) right)
               (sql-numeric-rational remainder)))))

(cl-spec:defproperty decimal-div-rem-identity
    ((left (range integer -1000000 1000000))
     (right (range integer -10000 10000))
     (left-scale (range integer 0 5))
     (right-scale (range integer 0 5)))
  (:about sql-numeric-div-trunc)
  (:trials (:normal 250))
  (let* ((a (make-sql-decimal left left-scale))
         (b (make-sql-decimal (if (zerop right) 1 right) right-scale))
         (quotient (sql-numeric-div-trunc a b))
         (remainder (sql-numeric-arithmetic "%" a b)))
    (= (sql-numeric-rational a)
       (+ (* (sql-numeric-rational quotient) (sql-numeric-rational b))
          (sql-numeric-rational remainder)))))

(rove:deftest decimal-div-rem-property
    (unit-check-property 'decimal-div-rem-identity))

(rove:deftest numeric-catalog-helper-functions
    (dolist (case '(("SELECT numeric_eq('NaN','NaN')::text" "true")
                    ("SELECT numeric_ne(1,2)::text" "true")
                    ("SELECT numeric_gt('Infinity','1')::text" "true")
                    ("SELECT numeric_ge(1,1)::text" "true")
                    ("SELECT numeric_lt('-Infinity','NaN')::text" "true")
                    ("SELECT numeric_le(1,1)::text" "true")
                    ("SELECT numeric_cmp('NaN','Infinity')::text" "1")
                    ("SELECT numeric_inc(1.20)::text" "2.20")
                    ("SELECT numeric_smaller(1.0,1.000)::text" "1.000")
                    ("SELECT numeric_larger(1.0,1.000)::text" "1.000")
                    ("SELECT numeric_uminus('-Infinity')::text" "Infinity")
                    ("SELECT numeric_uplus(1.00)::text" "1.00")))
      (rove:ok (equal (list (list (second case))) (subquery-test-rows (first case)))
               (first case)))
  (rove:ok (eq +null+ (eval-func "numeric_eq" (list +null+ 1))))
  (rove:ok (not (analyzed-expression-volatile-p '(:func "numeric_inc" nil :type :numeric))))
  (let* ((call '(:func "numeric_inc" ((:const 1 :type :numeric :typmod -1))
                 :type :numeric :typmod -1))
         (folded (fold-column-default call)))
    (rove:ok (eq :const (first folded)))
    (rove:ok (= 2 (second folded)))))

(rove:deftest numeric-div-mod-functions
    (dolist (case '(("SELECT div(-7::numeric,2::numeric)::text" "-3")
                    ("SELECT numeric_div_trunc(7,2)::text" "3")
                    ("SELECT mod(-7,3)::text" "-1")
                    ("SELECT mod(7.50::numeric,2::numeric)::text" "1.50")
                    ("SELECT numeric_add(1.20::numeric,2::numeric)::text" "3.20")
                    ("SELECT numeric_sub(1::numeric,2::numeric)::text" "-1")
                    ("SELECT numeric_mul(1.20::numeric,2::numeric)::text" "2.40")
                    ("SELECT numeric_div(1::numeric,2::numeric)::text" "0.50000000000000000000")))
      (rove:ok (equal (list (list (second case))) (subquery-test-rows (first case))) (first case)))
  (unit-check-property 'numeric-div-rem-identity))

(cl-spec:defproperty integer-mod-alias-remainder
    ((left (range integer -32768 32767))
     (right (range integer -32768 32767))
     (width (range integer 0 2)))
  (:about eval-func)
  (:trials (:normal 250))
  (let* ((name (nth width '("int2mod" "int4mod" "int8mod")))
         (divisor (if (zerop right) 1 right))
         (result (eval-func name (list left divisor))))
    (and (= left (+ (* (truncate left divisor) divisor) result))
         (< (abs result) (abs divisor))
         (or (zerop result) (= (signum result) (signum left))))))

(rove:deftest remainder-operator-resolution
    (dolist (case '(("SELECT 5 % '2'" :int4 "1")
                    ("SELECT '5' % 2::int2" :int2 "1")
                    ("SELECT 5::int8 % '2'" :int8 "1")
                    ("SELECT 5::int2 % 2::int8" :int8 "1")
                    ("SELECT '5.5' % 2::numeric" :numeric "1.5")
                    ("SELECT NULL % 2" :int4 nil)
                    ("SELECT '3' % '2'" :bool "f")
                    ("SELECT NULL % NULL" :bool nil)
                    ("SELECT '-9223372036854775808'::int8 % '-1'" :int8 "0")))
      (let* ((statement (first (parse-statements (first case))))
             (expression (analyze-expr (getf (first (getf statement :targets)) :expr) nil)))
        (rove:ok (and (eq (expr-type expression) (second case))
                      (equal (value->text (eval-expr expression nil) (expr-type expression))
                             (third case)))
                 (first case))))
  (dolist (case '(("SELECT NULL::boolean % 2" "42883" "operator does not exist: boolean % integer")
                  ("SELECT 2 % NULL::text" "42883" "operator does not exist: integer % text")
                  ("SELECT 2::float8 % 1" "42883" "operator does not exist: double precision % integer")
                  ("SELECT 'bad' % 2" "22P02" nil)))
    (let ((condition (handler-case
                         (progn (analyze-expr
                                 (getf (first (getf (first (parse-statements (first case))) :targets)) :expr)
                                 nil)
                                nil)
                       (pg-error (error) error))))
      (rove:ok (and condition (string= (pg-error-sqlstate condition) (second case))
                    (or (null (third case))
                        (and (equal (pg-error-message condition) (third case))
                             (equal (pg-error-detail condition)
                                    "No operator of that name accepts the given argument types.")
                             (equal (pg-error-hint condition)
                                    "You might need to add explicit type casts."))))
               (first case)))))

(rove:deftest integer-catalog-resolution-details
    (dolist (case '(("SELECT int4mod('x',true)" "int4mod(unknown, boolean)")
                    ("SELECT pg_catalog.int4mod('x',true)" "pg_catalog.int4mod(unknown, boolean)")
                    ("SELECT int2mod(7,2)" "int2mod(integer, integer)")
                    ("SELECT int8and('x',true)" "int8and(unknown, boolean)")
                    ("SELECT int4mod()" "int4mod()")))
      (let ((condition (handler-case
                           (progn (subquery-test-rows (first case)) nil)
                         (pg-error (error) error))))
        (rove:ok (and condition (equal (pg-error-sqlstate condition) "42883")
                      (equal (pg-error-message condition)
                             (format nil "function ~a does not exist" (second case)))
                      (equal (pg-error-detail condition)
                             (if (equal (second case) "int4mod()")
                                 "No function of that name accepts the given number of arguments."
                                 "No function of that name accepts the given argument types."))
                      (equal (pg-error-hint condition)
                             (unless (equal (second case) "int4mod()")
                               "You might need to add explicit type casts.")))
                 (first case)))))

(rove:deftest numeric-resolution-unknown-signatures
    (dolist (case '(("SELECT mod('1','1')" "42725" "function mod(unknown, unknown) is not unique")
                    ("SELECT gcd(NULL,1::int2)" "42725" "function gcd(unknown, smallint) is not unique")
                    ("SELECT mod('x'::text,1)" "42883" "function mod(text, integer) does not exist")))
      (let ((condition (handler-case (progn (subquery-test-rows (first case)) nil)
                         (pg-error (error) error))))
        (rove:ok (and condition (equal (pg-error-sqlstate condition) (second case))
                      (equal (pg-error-message condition) (third case)))
                 (first case)))))

(rove:deftest numeric-function-resolution-diagnostics
    ;; C ParseFuncOrColumn: SQLSTATE, primary message, detail and hint.
    (dolist (case '(("SELECT gcd('2','4')" "42725" "gcd(unknown, unknown)" "ambiguous")
                    ("SELECT pg_catalog.lcm(NULL,1::int2)" "42725" "pg_catalog.lcm(unknown, smallint)" "ambiguous")
                    ("SELECT mod('x'::text,1)" "42883" "mod(text, integer)" "types")
                    ("SELECT scale('x'::text)" "42883" "scale(text)" "types")
                    ("SELECT pg_catalog.sin('x'::text)" "42883" "pg_catalog.sin(text)" "types")
                    ("SELECT atan2('x',true)" "42883" "atan2(unknown, boolean)" "types")
                    ("SELECT factorial(1.0)" "42883" "factorial(numeric)" "types")
                    ("SELECT div('x',true)" "42883" "div(unknown, boolean)" "types")
                    ("SELECT pg_catalog.numeric_eq('x',true)" "42883" "pg_catalog.numeric_eq(unknown, boolean)" "types")
                    ("SELECT width_bucket('x',true)" "42883" "width_bucket(unknown, boolean)" "types")
                    ("SELECT width_bucket(1,true,3,4)" "42883" "width_bucket(integer, boolean, integer, integer)" "types")
                    ("SELECT dsqrt(true)" "42883" "dsqrt(boolean)" "types")
                    ("SELECT pg_catalog.int4and('x',true)" "42883" "pg_catalog.int4and(unknown, boolean)" "types")
                    ("SELECT pi(1)" "42883" "pi(integer)" "count")
                    ("SELECT numeric_eq(1)" "42883" "numeric_eq(integer)" "count")
                    ("SELECT width_bucket(1)" "42883" "width_bucket(integer)" "count")
                    ("SELECT pg_catalog.cbrt()" "42883" "pg_catalog.cbrt()" "count")
                    ("SELECT round(x=>1)" "42883" "round(x => integer)" "names")
                    ("SELECT pg_catalog.random(min=>'x',max=>true)" "42883" "pg_catalog.random(min => unknown, max => boolean)" "types")
                    ("SELECT random(min=>'2',max=>'4')" "42725" "random(min => unknown, max => unknown)" "ambiguous")
                    ("SELECT pg_catalog.random(x=>1)" "42883" "pg_catalog.random(x => integer)" "count")
                    ("SELECT random(x=>1,y=>2)" "42883" "random(x => integer, y => integer)" "names")
                    ("SELECT random(1,min=>2)" "42883" "random(integer, min => integer)" "overlap")
                    ("SELECT pg_catalog.random(1,min=>2)" "42883" "pg_catalog.random(integer, min => integer)" "overlap")
                    ("SELECT random(1,min=>2,max=>3)" "42883" "random(integer, min => integer, max => integer)" "count")
                    ("SELECT setseed(x=>1)" "42883" "setseed(x => integer)" "names")
                    ("SELECT pg_catalog.setseed('x'::text)" "42883" "pg_catalog.setseed(text)" "types")))
      (destructuring-bind (sql state signature reason) case
        (let* ((condition (handler-case (progn (subquery-test-rows sql) nil)
                            (pg-error (error) error)))
               (ambiguous (equal reason "ambiguous"))
               (detail (cond (ambiguous "Could not choose a best candidate function.")
                             ((equal reason "count") "No function of that name accepts the given number of arguments.")
                             ((equal reason "names") "No function of that name accepts the given argument names.")
                             ((equal reason "overlap") "In the closest available match, an argument was specified both positionally and by name.")
                             (t "No function of that name accepts the given argument types.")))
               (hint (when (or ambiguous (equal reason "types"))
                       "You might need to add explicit type casts.")))
          (rove:ok (and condition
                        (equal (pg-error-sqlstate condition) state)
                        (equal (pg-error-message condition)
                               (format nil "function ~a ~a" signature
                                       (if ambiguous "is not unique" "does not exist")))
                        (equal (pg-error-detail condition) detail)
                        (equal (pg-error-hint condition) hint))
                   sql)))))

(rove:deftest qualified-numeric-resolution-errors
    (dolist (case '(("SELECT nonexistent.abs(NULL)" "3F000" "schema \"nonexistent\" does not exist")
                    ("SELECT public.abs(NULL)" "42883" "function public.abs(unknown) does not exist")
                    ("SELECT public.random(min=>1,max=>2)" "42883" "function public.random(min => integer, max => integer) does not exist")
                    ("SELECT public.abs(DISTINCT NULL)" "42883" "function public.abs(unknown) does not exist")
                    ("SELECT nonexistent.random(x=>1,2)" "42601" "positional argument cannot follow named argument")
                    ("SELECT public.abs(x=>1,x=>2)" "42601" "argument name \"x\" used more than once")
                    ("SELECT nonexistent.abs(x=>1,x=>no_such_numeric_argument())" "42883" "function no_such_numeric_argument() does not exist")))
      (let ((condition (handler-case (progn (subquery-test-rows (first case)) nil)
                         (pg-error (error) error))))
        (rove:ok (and condition
                      (equal (pg-error-sqlstate condition) (second case))
                      (equal (pg-error-message condition) (third case))
                      (null (pg-error-detail condition))
                      (null (pg-error-hint condition)))
                 (first case)))))

(rove:deftest qualified-numeric-order-diagnostics
    (let ((condition (handler-case
                         (progn (subquery-test-rows "SELECT public.abs(1 ORDER BY 1,2)") nil)
                       (pg-error (error) error))))
      (rove:ok (and condition
                    (equal (pg-error-sqlstate condition) "42883")
                    (equal (pg-error-message condition) "function public.abs(integer) does not exist")
                    (equal (pg-error-detail condition) "No aggregate function matches the given name and argument types.")
                    (equal (pg-error-hint condition) "Perhaps you misplaced ORDER BY; ORDER BY must appear after all regular arguments of the aggregate."))))
  (let ((condition (handler-case
                       (progn (subquery-test-rows "SELECT nonexistent.abs(1 ORDER BY 1,2)") nil)
                     (pg-error (error) error))))
    (rove:ok (and condition (equal (pg-error-sqlstate condition) "3F000")
                  (equal (pg-error-message condition) "schema \"nonexistent\" does not exist")
                  (null (pg-error-detail condition)) (null (pg-error-hint condition))))))

(rove:deftest numeric-resolution-preserves-argument-errors
    (dolist (case '(("SELECT pg_catalog.sin(no_such_numeric_argument())"
                     "42883" "function no_such_numeric_argument() does not exist")
                    ("SELECT pg_catalog.sin('x')" "22P02"
                     "invalid input syntax for type double precision: \"x\"")
                    ("SELECT pg_catalog.sin(sqrt(-1))" "2201F"
                     "cannot take square root of a negative number")
                    ("SELECT pg_catalog.random(min=>1,max=>no_such_numeric_argument())"
                     "42883" "function no_such_numeric_argument() does not exist")
                    ("SELECT pg_catalog.random(min=>no_such_numeric_argument(),1)"
                     "42883" "function no_such_numeric_argument() does not exist")))
      (let ((condition (handler-case (progn (subquery-test-rows (first case)) nil)
                         (pg-error (error) error))))
        (rove:ok (and condition
                      (equal (pg-error-sqlstate condition) (second case))
                      (equal (pg-error-message condition) (third case)))
                 (first case)))))

(rove:deftest integer-input-diagnostic-fields
    (dolist (width '(("int2" "smallint" -32768 32767)
                     ("int4" "integer" -2147483648 2147483647)
                     ("int8" "bigint" -9223372036854775808 9223372036854775807)))
      (destructuring-bind (type type-name minimum maximum) width
        (let* ((overflow (write-to-string (1+ maximum)))
               (inputs (append
                        (loop for input in (list "bad" "  bad  " "a\"b\\c"
                                                 (format nil "bad~%value") "" "1_"
                                                 (concatenate 'string overflow "x"))
                              collect (list input "22P02"))
                        (loop for input in (list overflow (write-to-string (1- minimum))
                                                 (format nil "  ~a  " overflow)
                                                 (concatenate 'string overflow "0x"))
                              collect (list input "22003")))))
          (dolist (input inputs)
            (destructuring-bind (text state) input
              (dolist (sql (list (format nil "SELECT '~a'::~a" text type)
                                 (format nil "SELECT ~aand('~a', 1::int2)" type text)
                                 (format nil "SELECT 1::~a & '~a'" type text)))
                (let ((condition (handler-case (progn (subquery-test-rows sql) nil)
                                   (pg-error (error) error))))
                  (rove:ok
                   (and condition
                        (equal (pg-error-sqlstate condition) state)
                        (equal (pg-error-message condition)
                               (if (equal state "22P02")
                                   (format nil "invalid input syntax for type ~a: \"~a\"" type-name text)
                                   (format nil "value \"~a\" is out of range for type ~a" text type-name)))
                        (null (pg-error-detail condition))
                        (null (pg-error-hint condition)))
                   sql)))))
          (rove:ok (equal (list (list (write-to-string minimum) (write-to-string maximum)))
                          (subquery-test-rows
                           (format nil "SELECT '~a'::~a::text, '~a'::~a::text"
                                   minimum type maximum type)))))))
  ;; Shift counts always use integer input, including smallint and bigint shifts.
  (dolist (sql '("SELECT 1::int2 << 'bad'" "SELECT int8shr(1, 'bad')"))
    (let ((condition (handler-case (progn (subquery-test-rows sql) nil)
                       (pg-error (error) error))))
      (rove:ok (and condition
                    (equal (pg-error-sqlstate condition) "22P02")
                    (equal (pg-error-message condition)
                           "invalid input syntax for type integer: \"bad\""))
               sql))))

(rove:deftest numeric-input-overflow-diagnostics
    ;; Storage bounds follow trailing-junk validation; exponent accumulation
    ;; overflows immediately, as set_var_from_str does in numeric.c.
    (dolist (input '("1e131072" "1e-16384" "0e-16384" "-1e-16384"
                     "1e1073741824" "0e1073741824" "1e-1073741824"
                     "1e1073741824junk" "1e1073741824_"))
      (let* ((sql (format nil "SELECT '~a'::numeric" input))
             (condition (handler-case (progn (subquery-test-rows sql) nil)
                          (pg-error (error) error))))
        (rove:ok (and condition
                      (equal (pg-error-sqlstate condition) "22003")
                      (equal (pg-error-message condition) "value overflows numeric format")
                      (null (pg-error-detail condition)) (null (pg-error-hint condition)))
                 sql)))
  (dolist (input '("1e131072junk" "1e-16384junk" "0e-16384junk"
                   "1e1073741823junk" "1e131072_"))
    (let* ((sql (format nil "SELECT '~a'::numeric" input))
           (condition (handler-case (progn (subquery-test-rows sql) nil)
                        (pg-error (error) error))))
      (rove:ok (and condition
                    (equal (pg-error-sqlstate condition) "22P02")
                    (equal (pg-error-message condition)
                           (format nil "invalid input syntax for type numeric: \"~a\"" input))
                    (null (pg-error-detail condition)) (null (pg-error-hint condition)))
               sql)))
  (rove:ok (equal '(("0" "16383"))
                  (subquery-test-rows
                   "SELECT '0e1073741823'::numeric::text, scale('1e-16383'::numeric)::text"))))

(rove:deftest numeric-float-input-diagnostics
    ;; float.c reports range errors for the recognized prefix before checking
    ;; trailing junk; syntax errors instead retain the complete original input.
    (dolist (case '(("SELECT float4abs('x')" "22P02" "real" "x")
                    ("SELECT float8abs('x')" "22P02" "double precision" "x")
                    ("SELECT float4abs('')" "22P02" "real" "")
                    ("SELECT float4abs(' 0x? ')" "22P02" "real" " 0x? ")
                    ("SELECT sin(' 1_2 ')" "22P02" "double precision" " 1_2 ")
                    ("SELECT sin('  x  ')" "22P02" "double precision" "  x  ")
                    ("SELECT float4abs('1e1000')" "22003" "real" "1e1000")
                    ("SELECT float8abs('1e1000')" "22003" "double precision" "1e1000")
                    ("SELECT sin('1e-1000')" "22003" "double precision" "1e-1000")
                    ("SELECT sin(' 1e1000 ')" "22003" "double precision" "1e1000")
                    ("SELECT sin(' 1e-1000 ')" "22003" "double precision" "1e-1000")
                    ("SELECT float4abs(' 1e1000 ')" "22003" "real" "1e1000")
                    ("SELECT float4abs(' 1e-1000 ')" "22003" "real" "1e-1000")
                    ("SELECT sin('a\"b')" "22P02" "double precision" "a\"b")
                    ("SELECT sin('1e1000junk')" "22003" "double precision" "1e1000")
                    ("SELECT float4abs('1e1000_')" "22003" "real" "1e1000")
                    ("SELECT sin('0x1p99999?')" "22003" "double precision" "0x1p99999")
                    ("SELECT float4abs(' 0x1p-99999? ')" "22003" "real" "0x1p-99999")
                    ("SELECT sin(' 1e-1000junk ')" "22003" "double precision" "1e-1000")
                    ("SELECT sin('12junk')" "22P02" "double precision" "12junk")
                    ("SELECT sin('1e+')" "22P02" "double precision" "1e+")
                    ("SELECT float4abs('0x1p-')" "22P02" "real" "0x1p-")
                    ("SELECT float4abs('0x1p2junk')" "22P02" "real" "0x1p2junk")
                    ("SELECT sin('1_2')" "22P02" "double precision" "1_2")
                    ("SELECT float4abs(' 1e40junk ')" "22003" "real" "1e40")))
      (destructuring-bind (sql state type input) case
        (let ((condition (handler-case (progn (subquery-test-rows sql) nil)
                           (pg-error (error) error))))
          (rove:ok (and condition
                        (equal (pg-error-sqlstate condition) state)
                        (equal (pg-error-message condition)
                               (if (equal state "22P02")
                                   (format nil "invalid input syntax for type ~a: \"~a\"" type input)
                                   (format nil "\"~a\" is out of range for type ~a" input type)))
                        (null (pg-error-detail condition)) (null (pg-error-hint condition)))
                   sql)))))

(rove:deftest numeric-float-incomplete-exponent-range-errors
    ;; strtod checks an overflowing mantissa even when the exponent is incomplete.
    (dolist (prefix '("" "0x"))
      (dolist (function '("sin" "float4abs"))
        (let* ((mantissa (concatenate 'string prefix "1"
                                      (make-string 400 :initial-element #\0)))
               (input (concatenate 'string mantissa (if (equal prefix "") "e+" "p+")))
               (sql (format nil "SELECT ~a('~a')" function input))
               (condition (handler-case (progn (subquery-test-rows sql) nil)
                            (pg-error (error) error))))
          (rove:ok (and condition
                        (equal (pg-error-sqlstate condition) "22003")
                        (equal (pg-error-message condition)
                               (format nil "\"~a\" is out of range for type ~a"
                                       mantissa (if (equal function "sin") "double precision" "real")))
                        (null (pg-error-detail condition)) (null (pg-error-hint condition)))
                   sql)))))

(cl-spec:defproperty numeric-resolution-diagnostic-fields
    ((qualified (member nil t))
     (reason (member :types :count :names :ambiguous)))
  (:about report-numeric-function-resolution-error)
  (:trials (:normal 50))
  (let* ((count-p (eq reason :count))
         (ambiguous-p (eq reason :ambiguous))
         (args (unless count-p (list (list :const "x" :type :text :typmod -1 :explicit-cast t))))
         (condition (handler-case
                        (report-numeric-function-resolution-error
                         "sin" args :schema (when qualified "pg_catalog")
                         :ambiguous-p ambiguous-p :named-p (eq reason :names))
                      (pg-error (error) error))))
    (and condition
         (equal (pg-error-sqlstate condition) (if ambiguous-p "42725" "42883"))
         (equal (pg-error-message condition)
                (format nil "function ~asin(~a) ~a"
                        (if qualified "pg_catalog." "") (if count-p "" "text")
                        (if ambiguous-p "is not unique" "does not exist")))
         (equal (pg-error-detail condition)
                (case reason
                  (:ambiguous "Could not choose a best candidate function.")
                  (:count "No function of that name accepts the given number of arguments.")
                  (:names "No function of that name accepts the given argument names.")
                  (t "No function of that name accepts the given argument types.")))
         (equal (pg-error-hint condition)
                (when (member reason '(:types :ambiguous))
                  "You might need to add explicit type casts.")))))

(rove:deftest integer-mod-catalog-aliases
    (dolist (case '(("int2mod" :int2 "-32768")
                    ("int4mod" :int4 "-2147483648")
                    ("int8mod" :int8 "-9223372036854775808")))
      (destructuring-bind (name type minimum) case
        (let* ((sql (format nil
                            "SELECT ~a('-7','3')::text, ~a('7','-3')::text, ~a('~a','-1')::text, ~a(NULL,'0')::text"
                            name name name minimum name))
               (statement (first (parse-statements (format nil "SELECT ~a('7','2')" name))))
               (call (analyze-expr (getf (first (getf statement :targets)) :expr) nil)))
          (rove:ok (equal (list (list "-1" "1" "0" +null+)) (subquery-test-rows sql)) name)
          (rove:ok (string= name (second call)) name)
          (rove:ok (eq type (expr-type call)) name)
          (rove:ok (not (analyzed-expression-volatile-p call)) name)
          (rove:ok (having-immutable-function-p name) name)
          (rove:ok (equal (list :const 1 :type type :typmod -1) (fold-column-default call)) name))
        (let ((condition (handler-case
                             (progn (subquery-test-rows (format nil "SELECT ~a('1','0')" name)) nil)
                           (pg-error (error) error))))
          (rove:ok (and condition (string= (pg-error-sqlstate condition) "22012")) name))))
  (dolist (case '(("SELECT int2mod(7,2)" "42883")
                  ("SELECT int4mod(7::int8,2)" "42883")
                  ("SELECT int8mod(7.0,2)" "42883")
                  ("SELECT int4mod(1)" "42883")
                  ("SELECT DISTINCT int4mod(x,2) FROM (SELECT 1 AS x UNION ALL SELECT 2) t ORDER BY mod(x,2)" "42P10")
                  ("SELECT DISTINCT mod(x,2) FROM (SELECT 1 AS x UNION ALL SELECT 2) t ORDER BY int4mod(x,2)" "42P10")))
    (let ((condition (handler-case (progn (subquery-test-rows (first case)) nil)
                       (pg-error (error) error))))
      (rove:ok (and condition (string= (pg-error-sqlstate condition) (second case))) (first case))))
  (unit-check-property 'integer-mod-alias-remainder))

(cl-spec:defproperty numeric-gcd-divides-inputs
    ((left (range integer -1000000 1000000))
     (right (range integer -1000000 1000000))
     (scale (range integer 0 5)))
  (:about sql-numeric-gcd-lcm)
  (:trials (:normal 250))
  (let* ((a (make-sql-decimal left scale))
         (b (make-sql-decimal right scale))
         (result (sql-numeric-gcd-lcm a b nil))
         (multiple (sql-numeric-gcd-lcm a b t))
         (divisor (sql-numeric-coefficient result)))
    (and (= (sql-numeric-scale result) scale)
         (= (sql-numeric-scale multiple) scale)
         (not (minusp divisor))
         (= divisor (gcd left right))
         (= (* divisor (sql-numeric-coefficient multiple)) (abs (* left right)))
         (if (zerop divisor) (and (zerop left) (zerop right))
             (and (zerop (rem left divisor)) (zerop (rem right divisor)))))))

(rove:deftest numeric-gcd-lcm-factorial
    (dolist (case '(("SELECT gcd(24,18)::text" "6")
                    ("SELECT lcm(-24,18)::text" "72")
                    ("SELECT gcd(1.20::numeric,0.45::numeric)::text" "0.15")
                    ("SELECT lcm(1.20::numeric,0.45::numeric)::text" "3.60")
                    ("SELECT factorial(10)::text" "3628800")
                    ("SELECT factorial(0)::text" "1")
                    ("SELECT gcd('Infinity'::numeric,1)::text" "NaN")))
      (rove:ok (equal (list (list (second case))) (subquery-test-rows (first case))) (first case)))
  (unit-check-property 'numeric-gcd-divides-inputs))

(rove:deftest numeric-gcd-lcm-cancellation
    (dolist (lcm-p '(nil t))
      (let ((*backend* (make-backend)))
        (setf (backend-cancel-pending *backend*) t)
        (let ((condition (handler-case
                             (progn (sql-numeric-gcd-lcm (make-sql-decimal 55 0)
                                                         (make-sql-decimal 34 0) lcm-p)
                                    nil)
                           (pg-error (error) error))))
          (rove:ok (and condition (string= (pg-error-sqlstate condition) "57014")))
          (rove:ok (null (backend-cancel-pending *backend*)))))))

(rove:deftest numeric-factorial-cancellation
    ;; numeric_fac's loop has no iterations for 0, 1, or 2.
    (dolist (case '((0 "1") (1 "1") (2 "2")))
      (let ((*backend* (make-backend)))
        (setf (backend-cancel-pending *backend*) t)
        (rove:ok (string= (second case) (sql-numeric-output (sql-factorial (first case)))))
        (rove:ok (backend-cancel-pending *backend*))))
  ;; The first multiplication at 3 must notice and consume cancellation.
  (let ((*backend* (make-backend)))
    (setf (backend-cancel-pending *backend*) t)
    (let ((condition (handler-case (progn (sql-factorial 3) nil)
                       (pg-error (error) error))))
      (rove:ok (and condition (string= (pg-error-sqlstate condition) "57014")))
      (rove:ok (null (backend-cancel-pending *backend*))))))

(cl-spec:defproperty numeric-rounding-is-symmetric
    ((coefficient (range integer -10000000 10000000))
     (input-scale (range integer 0 6))
     (target-scale (range integer -4 6)))
  (:about sql-numeric-round-or-trunc)
  (:trials (:normal 250))
  (let* ((positive (make-sql-decimal (abs coefficient) input-scale))
         (negative (sql-numeric-negate positive)))
    (every (lambda (round-p)
             (let ((a (sql-numeric-round-or-trunc positive target-scale round-p))
                   (b (sql-numeric-round-or-trunc negative target-scale round-p)))
               (and (= (sql-numeric-rational a) (- (sql-numeric-rational b)))
                    (= (sql-numeric-scale a) (max 0 target-scale)))))
           '(t nil))))

(rove:deftest numeric-rounding-property
    (unit-check-property 'numeric-rounding-is-symmetric))

(rove:deftest numeric-special-properties-and-indexes
    (let ((data (cl-spec:result-data (cl-spec:run-property 'numeric-special-total-order :seed 42)))
          (values (list :numeric-negative-infinity -1 0 1 :numeric-positive-infinity :numeric-nan)))
      (rove:ok (eq :passed (getf data :status)) (format nil "~s" data))
      (loop for rest on values while (rest rest)
            do (rove:ok (key< (encode-index-key (list (first rest)) '(:numeric))
                              (encode-index-key (list (second rest)) '(:numeric)))))))

(cl-spec:defproperty bound-projection-matches-interpreter
    ((left (range integer -100 100)) (right (range integer 1 101)))
  (:about bind-scalar-projection)
  (:trials (:normal 32))
  (let* ((expressions
           (loop for type in '(:int2 :int4 :int8 :numeric :float4 :float8)
                 collect `(:binop "/"
                                  (:cast (:col 1 :type :int4) :type ,type :typmod -1)
                                  (:cast (:parameter 1 :type :int4) :type ,type :typmod -1)
                                  :type ,type :typmod -1)))
         (targets (mapcar (lambda (expr) (list :expr expr)) expressions))
         (project (bind-scalar-projection targets))
         (row (vector left)))
    (and project
         (loop for divisor in (list right (- right) +null+)
               for *query-parameter-values* = (vector divisor)
               for result = (funcall project row)
               for previous = nil then saved
               for saved = (car result)
               always (and (eq (cdr result) row)
                           (not (eq previous saved))
                           (loop for expr in expressions for actual across saved
                                 for expected = (eval-expr expr row)
                                 always (if (floatp expected)
                                            (and (eq (type-of expected) (type-of actual))
                                                 (= (sql-float-bits expected (expr-type expr))
                                                    (sql-float-bits actual (expr-type expr))))
                                            (equalp actual expected))))))))

(rove:deftest arithmetic-projection-evaluates-both-operands
    (unit-check-property 'bound-projection-matches-interpreter)
  (let* ((targets '((:expr (:binop "+" (:col 1 :type :int4)
                            (:binop "/" (:col 2 :type :int4) (:col 3 :type :int4) :type :int4)
                            :type :int4))))
         (project (bind-scalar-projection targets)))
    (rove:ok (eq +null+ (svref (car (funcall project (vector +null+ 1 1))) 0)))
    (dolist (case '(("22012" 1 0) ("22003" -2147483648 -1)))
      (rove:ok (equal (first case)
                      (handler-case (funcall project (vector +null+ (second case) (third case)))
                        (pg-error (e) (pg-error-sqlstate e)))))))
  (rove:ok (null (bind-scalar-projection
                  '((:expr (:binop "-" (:col 1 :type :date) (:col 2 :type :date) :type :int4)))))))

(cl-spec:defproperty bounded-float-arithmetic-preserves-modes
    ((a (range integer -60 59)) (b (range integer -60 59)))
  (:about sql-float-arithmetic)
  (:trials (:normal 64))
  (flet ((check (prototype type)
           (let ((left (scale-float prototype a))
                 (right (scale-float (* prototype -1.5) b)))
             (loop for op in '("+" "-" "*" "/")
                   for function in (list #'+ #'- #'* #'/)
                   for expected = (sb-int:with-float-traps-masked (:inexact)
                                    (funcall function left right))
                   always
                   (loop for flags in '(nil (:inexact))
                         always
                         (sb-int:with-float-traps-masked (:inexact)
                           (sb-int:set-floating-point-modes :accrued-exceptions flags :current-exceptions flags)
                           (let* ((before (sb-vm:floating-point-modes))
                                  (actual (sql-float-arithmetic op left right)))
                             (and (= before (sb-vm:floating-point-modes))
                                  #+x86-64 (eq (not (null flags)) (sql-float-inexact-masked-and-set-p))
                                  (= (sql-float-bits expected type) (sql-float-bits actual type))))))))))
    (and (check 1f0 :float4) (check 1d0 :float8))))

(rove:deftest float-arithmetic-mode-and-range-boundaries
    (unit-check-property 'bounded-float-arithmetic-preserves-modes)
  (dolist (one '(1f0 1d0))
    (dolist (exponent '(-61 -60 59 60))
      (rove:ok (eq (<= -60 exponent 59)
                   (sql-float-bounded-operand-p (scale-float one exponent)))))
    (rove:ok (not (sql-float-bounded-operand-p (- one one)))))
  (dolist (maximum (list most-positive-single-float most-positive-double-float))
    (flet ((state (op x y)
             (handler-case (sql-float-arithmetic op x y)
               (pg-error (e) (pg-error-sqlstate e)))))
      (rove:ok (equal "22003" (state "*" maximum maximum)))
      (rove:ok (equal "22003" (state "/" (scale-float (float 1 maximum) -62) maximum)))
      (rove:ok (equal "22012" (state "/" maximum (float 0 maximum)))))))

(cl-spec:defproperty float4-text-roundtrip
    ((coefficient (range integer -1000000 1000000))
     (scale (range integer 0 5)))
  (:about sql-float-input)
  (:trials (:normal 250))
  (let* ((text (sql-numeric-output (make-sql-decimal coefficient scale)))
         (value (sql-float-input text :float4))
         (restored (sql-float-input (sql-float-output value :float4) :float4)))
    (= (sb-kernel:single-float-bits value) (sb-kernel:single-float-bits restored))))

(cl-spec:defproperty julian-calendar-roundtrip
    ((julian (range integer 0 2147483493)))
  (:about sql-julian-to-date)
  (:trials (:normal 500))
  (multiple-value-bind (year month day) (sql-julian-to-date julian)
    (= julian (sql-date-to-julian year month day))))

(rove:deftest julian-calendar-known-dates
    (dolist (case '((2000 1 1 2451545) (1970 1 1 2440588) (0 1 1 1721060)
                    (-4713 11 24 0)))
      (destructuring-bind (year month day julian) case
        (rove:ok (= julian (sql-date-to-julian year month day)))
        (rove:ok (equal (list year month day) (multiple-value-list (sql-julian-to-date julian))))))
  (unit-check-property 'julian-calendar-roundtrip))

(rove:deftest date-input-output
    (dolist (case '(("2000-01-01" 0 "2000-01-01")
                    ("1970-01-01" -10957 "1970-01-01")
                    ("0001-01-01 BC" -730485 "0001-01-01 BC")
                    ("infinity" 2147483647 "infinity")))
      (let ((value (sql-date-input (first case))))
        (rove:ok (= (second case) value))
        (rove:ok (string= (third case) (sql-date-output value))))))

(rove:deftest timetz-default-zone-uses-reference-date
    (let ((zone (sql-load-timezone "Europe/Warsaw")))
      (rove:ok (string= "12:00:00+01" (sql-timetz-output (sql-timetz-input "12:00" -1 zone 1704067200))))
      (rove:ok (string= "12:00:00+02" (sql-timetz-output (sql-timetz-input "12:00" -1 zone 1719835200))))))

(rove:deftest absolute-datetime-input-resolves-only-needed-session-defaults
    (let ((zone (sql-load-timezone "Europe/Warsaw"))
          (unexpected (lambda () (error "unexpected session default lookup"))))
      (rove:ok (= (sql-timestamp-input "2000-01-01 01:00:00+01" -1 t unexpected :mdy unexpected) 0))
      (rove:ok (= (sql-timestamp-input "2000-01-01 01:00:00" -1 t (lambda () zone) :mdy unexpected)
                  0))
      (rove:ok (= (sql-time-input "01:00:00" -1 unexpected) 3600000000))
      (rove:ok (string= (sql-timetz-output
                         (sql-timetz-input "01:00:00+01:30" -1 unexpected nil unexpected))
                        "01:00:00+01:30"))
      (rove:ok (= (sql-time-input "now" -1 (lambda () 3600000000)) 3600000000))))

(rove:deftest relative-datetime-uses-transaction-instant
    (let* ((zone (sql-load-timezone "Europe/Warsaw"))
           (unix (+ (* (+ (* (sql-tz-days-from-civil 2024 3 30) 86400) 84600) 1000000) 123456))
           (today (sql-timestamp-input "today" -1 t zone :mdy unix))
           (tomorrow (sql-timestamp-input "tomorrow" -1 t zone :mdy unix))
           (now (sql-timestamp-input "now" -1 t zone :mdy unix))
           (local-now (sql-timestamp-input "now" -1 nil zone :mdy unix)))
      (rove:ok (= now (- unix 946684800000000)))
      (rove:ok (string= "2024-03-31 00:30:00.123456" (sql-timestamp-output local-now nil)))
      (rove:ok (= (- tomorrow today) (* 23 3600000000)))
      (rove:ok (string= "00:30:00.123456+01"
                        (sql-timetz-output (sql-timetz-input "now" -1 zone nil unix))))))

(rove:deftest explicit-interval-units-retain-calendar-fields
    (dolist (case '(("-2 YRS" -24 0 0)
                    ("+3 WEEKS" 0 21 0)
                    ("5 ms" 0 0 5000)
                    ("-7 usec" 0 0 -7)
                    ("1 YEAR -2 months 3 weeks -4 DAYS -0.125 seconds +2 ms" 10 17 -123000)
                    ("+.5 minutes" 0 0 30000000)
                    ("1.0000006 seconds" 0 0 1000001)))
      (destructuring-bind (text months days microseconds) case
        (let ((expected (make-sql-interval months days microseconds)))
          (rove:ok (equalp (sql-interval-input text) expected))
          (rove:ok (equalp (sql-interval-input (concatenate 'string " " text " ")) expected)))))
  (rove:ok (rove:signals (sql-interval-input "1 second 2 secs") 'pg-error)))

(rove:deftest interval-generic-typmod-ddl-roundtrip
    (let* ((typmod (logior (ash 4 16) 3))
           (column (make-pg-column :name "i" :type :interval :typmod typmod))
           (sql (format nil "CREATE TABLE x (~a)" (catalog-column-definition-sql column)))
           (statement (first (parse-statements sql))))
      (rove:ok (= typmod (getf (first (getf statement :columns)) :typmod)))))

(rove:deftest json-variadic-canonical-replay
    (let* ((table (make-pg-class :name "t" :columns #()))
           (source (first (parse-statements "SELECT jsonb_build_array(VARIADIC ARRAY['2020-01-02'::date])")))
           (raw (getf (first (getf source :targets)) :expr))
           (cooked (analyze-expr raw table))
           (sql (catalog-canonical-expression-sql cooked table))
           (parsed (getf (first (getf (first (parse-statements (concatenate 'string "SELECT " sql))) :targets)) :expr))
           (replayed (analyze-expr parsed table)))
      (rove:ok (search "VARIADIC" sql))
      (rove:ok (string= (sql-jsonb-output (eval-expr cooked #()))
                        (sql-jsonb-output (eval-expr replayed #()))))
      (rove:ok (string= "[\"2020-01-02\"]" (sql-jsonb-output (eval-expr replayed #()))))))

(rove:deftest temporal-check-canonical-replay
    (let* ((*backend* (make-backend))
           (column (make-pg-column :name "d" :type :date :typmod -1 :attnum 1))
           (table (make-pg-class :name "t" :columns (vector column)))
           (source (first (parse-statements "SELECT d = ANY('{01/02/2024,04/03/2024}')")))
           (raw (getf (first (getf source :targets)) :expr)))
      (setf (gethash "datestyle" (backend-settings *backend*)) "ISO, DMY")
      (let* ((cooked (analyze-expr raw table))
             (sql (catalog-canonical-expression-sql cooked table))
             (parsed (getf (first (getf (first (parse-statements (concatenate 'string "SELECT " sql))) :targets)) :expr)))
        (rove:ok (catalog-temporal-constant-p cooked))
        (setf (gethash "datestyle" (backend-settings *backend*)) "ISO, MDY")
        (let ((replayed (analyze-expr parsed table)))
          (rove:ok (eval-expr replayed (vector (sql-date-input "2024-02-01"))))
          (rove:ok (not (eval-expr replayed (vector (sql-date-input "2024-01-02")))))))))

(rove:deftest temporal-default-contract-distinguishes-cooked-values
    (let* ((*backend* (make-backend))
           (column (make-pg-column :name "d" :type :date :typmod -1 :attnum 1))
           (raw '(:const "01/02/2024")))
      (setf (pg-column-default-sql column) "'01/02/2024'"
            (gethash "datestyle" (backend-settings *backend*)) "ISO, DMY"
            (pg-column-default-expression column) (cook-column-default raw column))
      (let ((dmy-definition (catalog-column-definition-sql column)))
        (setf (gethash "datestyle" (backend-settings *backend*)) "ISO, MDY"
              (pg-column-default-expression column) (cook-column-default raw column))
        (rove:ok (not (string= dmy-definition (catalog-column-definition-sql column)))))))

(rove:deftest temporal-replay-retains-runtime-text-cast
    (let* ((*backend* (make-backend))
           (column (make-pg-column :name "d" :type :date :typmod -1 :attnum 1))
           (statement (first (parse-statements "SELECT COALESCE(('01/02/2024'::text)::date, DATE '2024-03-04')")))
           (raw (getf (first (getf statement :targets)) :expr)))
      (setf (gethash "datestyle" (backend-settings *backend*)) "ISO, DMY")
      (let* ((cooked (cook-column-default raw column))
             (sql (catalog-canonical-expression-sql cooked))
             (parsed (getf (first (getf (first (parse-statements (concatenate 'string "SELECT " sql))) :targets)) :expr)))
        (setf (gethash "datestyle" (backend-settings *backend*)) "ISO, MDY")
        (let ((replayed (cook-column-default parsed column)))
          (rove:ok (= (sql-date-input "2024-01-02") (eval-expr replayed #())))))))

(rove:deftest timestamptz-default-replay-retains-instant
    (let* ((*backend* (make-backend))
           (column (make-pg-column :name "z" :type :timestamptz :typmod -1 :attnum 1))
           (raw '(:const "01/02/2024 12:00:00")))
      (setf (gethash "datestyle" (backend-settings *backend*)) "ISO, DMY"
            (gethash "timezone" (backend-settings *backend*)) "Europe/Warsaw")
      (let* ((cooked (cook-column-default raw column))
             (original (eval-expr cooked #()))
             (sql (catalog-canonical-expression-sql cooked))
             (parsed (getf (first (getf (first (parse-statements (concatenate 'string "SELECT " sql))) :targets)) :expr)))
        (setf (gethash "datestyle" (backend-settings *backend*)) "ISO, MDY"
              (gethash "timezone" (backend-settings *backend*)) "UTC")
        (rove:ok (= original (eval-expr (cook-column-default parsed column) #()))))))

(rove:deftest timestamp-calendar-roundtrip
    (dolist (case '(("2000-01-01 00:00:00" 0 "2000-01-01 00:00:00")
                    ("1999-12-31 23:59:59.25" -750000 "1999-12-31 23:59:59.25")
                    ("0001-01-01 00:00:00 BC" -63113904000000000 "0001-01-01 00:00:00 BC")))
      (let ((value (sql-timestamp-input (first case) -1 nil)))
        (rove:ok (= (second case) value))
        (rove:ok (string= (third case) (sql-timestamp-output value nil))))))

(cl-spec:defproperty interval-month-equals-thirty-days
    ((months (range integer -1000000 1000000))
     (days (range integer -1000000 1000000))
     (micros (range integer -1000000000 1000000000)))
  (:about sql-interval-comparison-value)
  (:trials (:normal 500))
  (= (sql-interval-comparison-value (make-sql-interval months days micros))
     (sql-interval-comparison-value (make-sql-interval 0 (+ (* 30 months) days) micros))))

(cl-spec:defproperty timetz-key-compares-utc-then-zone
    ((offset (range integer -36000 36000)) (micros (range integer 0 50000000000)))
  (:about sql-timetz-comparison-values)
  (:trials (:normal 250))
  (multiple-value-bind (utc zone) (sql-timetz-comparison-values (make-sql-timetz micros offset))
    (and (= utc (+ micros (* offset 1000000))) (= zone offset))))

(cl-spec:defproperty timezone-utc-is-fixed
    ((second (range integer -100000000000 100000000000)))
  (:about sql-timezone-offset-at)
  (:trials (:normal 250))
  (= 0 (sql-timezone-offset-at (sql-load-timezone "UTC") second)))

(rove:deftest timezone-abbreviations-follow-transitions
    (let ((zone (sql-load-timezone "Europe/Warsaw")))
      (dolist (case '((2024 1 "CET") (2024 7 "CEST")
                      (2050 1 "CET") (2050 7 "CEST")))
        (destructuring-bind (year month abbreviation) case
          (rove:ok (string= abbreviation
                            (sql-timezone-abbreviation-at
                             zone (* 86400 (sql-tz-days-from-civil year month 15)))))))))

(rove:deftest standalone-posix-timezone-rules
    (rove:ok (equal (sql-parse-tzif-footer "+05:30" t) '(-19800)))
  (rove:ok (equal (sql-parse-tzif-footer "EAST-5:45" t) '(20700)))
  (rove:ok (equal (sql-parse-tzif-footer "STD5DST" t)
                  (sql-parse-tzif-footer "STD5DST,M3.2.0,M11.1.0" t)))
  (rove:ok (equal (sql-parse-tzif-footer "STD5DST4;M3.2.0,M11.1.0" t)
                  (sql-parse-tzif-footer "STD5DST,M3.2.0,M11.1.0" t)))
  (rove:ok (equal (sql-parse-tzif-footer "STD_XX4" t) '(-14400)))
  (rove:ok (equal (sql-parse-tzif-footer "<>5" t) '(-18000)))
  (rove:ok (null (ignore-errors (sql-parse-tzif-footer "STD5DST;M3.2.0,M11.1.0" t))))
  (rove:ok (null (ignore-errors (sql-parse-tzif-footer "-0530" t)))))

(rove:deftest timezone-directory-selection
    (let* ((installed (uiop:temporary-directory))
           (override (asdf:system-source-directory "pg"))
           (missing (merge-pathnames "pg/nonexistent-tzdir/" override)))
      (rove:ok (equal (sql-select-timezone-directory nil installed) (truename installed)))
      (rove:ok (equal (sql-select-timezone-directory (namestring override) installed)
                      (truename override)))
      (rove:ok (equal (sql-select-timezone-directory "" missing) #p"/usr/share/zoneinfo/"))
      (rove:ok (null (ignore-errors (sql-select-timezone-directory (namestring missing) installed))))))

(cl-spec:defproperty iso-interval-hours-retain-value
    ((hours (range integer -100000 100000)))
  (:about sql-iso8601-interval-input)
  (:trials (:normal 250))
  (let ((interval (sql-iso8601-interval-input (format nil "PT~dH" hours))))
    (and (zerop (sql-interval-months interval))
         (zerop (sql-interval-days interval))
         (= (sql-interval-microseconds interval) (* hours 3600000000)))))

(cl-spec:defproperty interval-year-typmod-truncates
    ((months (range integer -100000 100000)) (days (range integer -1000 1000)))
  (:about sql-interval-adjust-typmod)
  (:trials (:normal 250))
  (let ((value (sql-interval-adjust-typmod
                (make-sql-interval months days 1234567) (logior (ash 4 16) #xffff))))
    (and (= (sql-interval-months value) (* 12 (truncate months 12)))
         (zerop (sql-interval-days value))
         (zerop (sql-interval-microseconds value)))))

(cl-spec:defproperty interval-scaling-identity
    ((months (range integer -10000 10000)) (days (range integer -10000 10000))
                                           (micros (range integer -100000000000 100000000000)))
  (:about sql-interval-scale)
  (:trials (:normal 250))
  (let ((result (sql-interval-scale (make-sql-interval months days micros) 1d0 nil)))
    (and (= months (sql-interval-months result))
         (= days (sql-interval-days result))
         (= micros (sql-interval-microseconds result)))))

(cl-spec:defproperty date-two-digit-year-window
    ((year (range integer 0 99)))
  (:about sql-date-input)
  (:trials (:normal 250))
  (let* ((expanded (+ year (if (< year 70) 2000 1900)))
         (short (format nil "01/02/~2,'0d" year))
         (long (format nil "~4,'0d-01-02" expanded)))
    (= (sql-date-input short nil :mdy) (sql-date-input long))))

(rove:deftest time-arithmetic-resolves-interval-overloads
    (dolist (sql '("SELECT (TIME '01:30' * 2)::text"
                   "SELECT (2 * TIME '01:30')::text"
                   "SELECT (TIME '06:00' / 2)::text"))
      (rove:ok (equal '(("03:00:00")) (subquery-test-rows sql)) sql))
  (rove:ok (equal '(("12:34:56.123456" "03:30:00"))
                  (subquery-test-rows
                   "SELECT (TIME '12:34:56.123456'::interval)::text, (TIME '05:00' - TIME '01:30')::text")))
  (rove:ok (equal '(("01:00:00"))
                  (subquery-test-rows "SELECT (INTERVAL '2 hours' - TIME '01:00')::text")))
  (rove:ok (signals-sqlstate-p "42725" (subquery-test-rows "SELECT TIME '01:00' + TIME '02:00'"))))

(cl-spec:defproperty integer-float-exact-casts
    ((small (range integer -32768 32767))
     (medium (range integer -16777216 16777216))
     (wide (range integer -9007199254740992 9007199254740992)))
  (:about sql-cast-value)
  (:trials (:normal 150))
  (flet ((exact-p (value source target format)
           (let ((result (sql-cast-value value source target -1)))
             (and (typep result format) (= value (rational result))))))
    (and (exact-p small :int2 :float4 'single-float)
         (exact-p small :int2 :float8 'double-float)
         (exact-p medium :int4 :float4 'single-float)
         (exact-p medium :int4 :float8 'double-float)
         (exact-p medium :int8 :float4 'single-float)
         (exact-p wide :int8 :float8 'double-float))))

(rove:deftest float-expression-casts
    (unit-check-property 'integer-float-exact-casts)
  ;; At the first two ties beyond each exact interval, round to even.
  (loop for target in '(:float4 :float8) for precision in '(24 53)
        for limit = (ash 1 precision)
        do (dolist (sign '(-1 1))
             (loop for offset in '(-1 0 1 2 3) for rounded in '(-1 0 0 2 4)
                   for value = (* sign (+ limit offset))
                   do (rove:ok (= (* sign (+ limit rounded))
                                  (rational (sql-cast-value value :int8 target -1))))))
           (rove:ok (eq +null+ (sql-cast-value +null+ :int8 target -1))))
  (dolist (case '(("SELECT '1.25'::real::text" "1.25")
                  ("SELECT '-0'::double precision::text" "-0")
                  ("SELECT 'Infinity'::float8::text" "Infinity")
                  ("SELECT 'NaN'::float4::text" "NaN")
                  ("SELECT 2.5::float8::int" 2)))
    (rove:ok (equal (list (list (second case))) (subquery-test-rows (first case))) (first case))))

(rove:deftest float-expression-arithmetic
    (dolist (case '(("SELECT ('1.25'::real + '2.5'::real)::text" "3.75")
                    ("SELECT ('NaN'::float8/0::float8)::text" "NaN")
                    ("SELECT ('Infinity'::float8-'Infinity'::float8)::text" "NaN")))
      (rove:ok (equal (list (list (second case))) (subquery-test-rows (first case))) (first case)))
  (rove:ok (equal '((t t)) (subquery-test-rows "SELECT 'NaN'::float8='NaN'::float8, 'NaN'::float8>'Infinity'::float8"))))

(cl-spec:defproperty numeric-operator-unknown-coercion
    ((n (range integer -100 100)))
  (:about analyze-binop-expression)
  (:trials (:normal 100))
  (equal (subquery-test-rows (format nil "SELECT (1.20 + '~d')::text" n))
         (subquery-test-rows (format nil "SELECT (1.20 + ~d::numeric)::text" n))))

(rove:deftest numeric-operator-unknown-literals
    (dolist (case '(("SELECT (1.2 + '3')::text" "4.2")
                    ("SELECT ('3' - 1.2)::text" "1.8")
                    ("SELECT (1.2 * '3')::text" "3.6")
                    ("SELECT (1.2 / '3')::text" "0.40000000000000000000")
                    ("SELECT (1.2 % '3')::text" "1.2")))
      (rove:ok (equal (list (list (second case))) (subquery-test-rows (first case))) (first case)))
  (rove:ok (equal (list (list +null+ +null+)) (subquery-test-rows "SELECT NULL + 1.2, 1.2 + NULL")))
  (dolist (sql '("SELECT 1.2 + 'bad'" "SELECT 'bad' + 1.2"))
    (let ((condition (handler-case (progn (subquery-test-rows sql) nil)
                       (pg-error (error) error))))
      (rove:ok (and condition (string= (pg-error-sqlstate condition) "22P02")) sql)))
  (rove:ok (equal '((t)) (subquery-test-rows "SELECT 1.2 = '1.2'")))
  (unit-check-property 'numeric-operator-unknown-coercion))

(rove:deftest numeric-operator-function-identity
    (dolist (sql '("SELECT DISTINCT @ x FROM (SELECT 4 AS x) s ORDER BY abs(x)"
                   "SELECT DISTINCT abs(x) FROM (SELECT 4 AS x) s ORDER BY @ x"
                   "SELECT DISTINCT |/ x FROM (SELECT 4 AS x) s ORDER BY sqrt(x)"
                   "SELECT DISTINCT sqrt(x) FROM (SELECT 4 AS x) s ORDER BY |/ x"
                   "SELECT DISTINCT ||/ x FROM (SELECT 8 AS x) s ORDER BY cbrt(x)"
                   "SELECT DISTINCT cbrt(x) FROM (SELECT 8 AS x) s ORDER BY ||/ x"
                   "SELECT DISTINCT int4and(x, 1) FROM (SELECT 4 AS x) s ORDER BY x & 1"
                   "SELECT DISTINCT x & 1 FROM (SELECT 4 AS x) s ORDER BY int4and(x, 1)"))
      (let ((condition (handler-case (progn (subquery-test-rows sql) nil)
                         (pg-error (error) error))))
        (rove:ok (and condition (string= (pg-error-sqlstate condition) "42P10")) sql)))
  (dolist (case '(("SELECT (@ -4)::text" "4")
                  ("SELECT (|/ 4)::text" "2")
                  ("SELECT (||/ 8)::text" "2")
                  ("SELECT int4and(7, 3)::text" "3")
                  ("SELECT int4not(1)::text" "-2")
                  ("SELECT int4abs(-4)::text" "4")))
    (rove:ok (equal (list (list (second case))) (subquery-test-rows (first case))) (first case))))

(rove:deftest numeric-literal-expressions
    (dolist (case '(("SELECT 1.50::text" "1.50")
                    ("SELECT (-1.25 + 2.00)::text" "0.75")
                    ("SELECT 1e-2::text" "0.01")))
      (rove:ok (equal (list (list (second case))) (subquery-test-rows (first case))) (first case))))

(cl-spec:defproperty integer-list-tokens-match-general-scanning
    ((a (range integer -1000000000 1000000000)) (b (range integer 0 1000000000)))
  (:about scan-integer-list-tail)
  (:trials (:normal 64))
  (let* ((sql (format nil "VALUES (~d,+~d, -0),~%(~d,~d,~d), (1e-2,0xF_F,2::int), (~d -- c~%,.5,3/*x*/+4)"
                      a b most-positive-fixnum (1+ most-positive-fixnum) (- b) a))
         (general (make-array (length sql) :element-type 'character :adjustable t :initial-contents sql)))
    (flet ((scan (source)
             (loop for token across (tokenize source)
                   collect (list (token-kind token) (token-value token) (token-pos token)
                                 (token-quoted-p token)))))
      (and (simple-string-p sql) (not (simple-string-p general))
           (equal (scan sql) (scan general))))))

(cl-spec:defproperty scanner-blocks-preserve-order-and-positions
    ((count (range integer 1 540)))
  (:about tokenize)
  (:trials (:normal 64))
  (let* ((sql (with-output-to-string (s)
                (dotimes (i count) (format s "~d," (mod i 10)))))
         (tokens (tokenize sql)))
    (and (= (length tokens) (1+ (* 2 count)))
         (eq :eof (token-kind (svref tokens (* 2 count))))
         (loop for token across tokens for index from 0
               always (and (= index (token-pos token))
                           (or (= index (* 2 count))
                               (equal (if (oddp index) "," (mod (ash index -1) 10))
                                      (token-value token))))))))

(rove:deftest scanner-storage-lifetime
    (unit-check-property 'scanner-blocks-preserve-order-and-positions)
  (dolist (size '(127 128 129 256 257))
    (let ((tokens (tokenize (make-string (1- size) :initial-element #\;))))
      (rove:ok (and (= size (length tokens))
                    (eq :eof (token-kind (svref tokens (1- size))))
                    (loop for i below (1- size) always (= i (token-pos (svref tokens i))))))))
  (let* ((*simple-query-parses* (make-array 16 :initial-element nil))
         (*simple-query-token-buffer* nil)
         (sql (format nil "SELECT ~{~d~^,~}; SELECT 8::numeric(7)" (loop for i below 180 collect i)))
         (original (parse-simple-message sql))
         (scratch *simple-query-token-buffer*)
         (deferred (parse-statements sql :collect-statement-text-p :defer))
         (shorter (concatenate 'string "SELECT 'λ'" (make-string 300 :initial-element #\Space))))
    (rove:ok (and scratch (every #'null scratch)))
    (rove:ok (equalp (parse-simple-message shorter)
                     (parse-statements shorter :collect-activity-text-p t)))
    (rove:ok (and (eq scratch *simple-query-token-buffer*) (every #'null scratch)))
    (rove:ok (equalp original (parse-statements sql :collect-activity-text-p t)))
    (rove:ok (equal "select $1 :: numeric ( 7 )"
                    (funcall (getf (second deferred) :normalized-statement-text))))
    (rove:ok (rove:signals (parse-simple-message (concatenate 'string shorter " '")) 'pg-error))
    (rove:ok (null *simple-query-token-buffer*))
    (rove:ok (equalp original (parse-simple-message sql)))
    (let ((larger (concatenate 'string sql "; " sql)))
      (rove:ok (equalp (parse-simple-message larger)
                       (parse-statements larger :collect-activity-text-p t)))
      (rove:ok (and (> (length *simple-query-token-buffer*) (length scratch))
                    (every #'null *simple-query-token-buffer*))))
    (rove:ok (rove:signals (parse-simple-message (concatenate 'string shorter " +")) 'pg-error))
    (rove:ok (null *simple-query-token-buffer*))))

(rove:deftest integer-list-scanning-preserves-token-and-error-positions
    (unit-check-property 'integer-list-tokens-match-general-scanning)
  (dolist (suffix '("12__3" "0x__1" "99_" "123suffix" "12$3" "12é"))
    (let ((sql (concatenate 'string "(1,-2),(+" suffix ")")))
      (rove:ok (handler-case (progn (tokenize sql) nil)
                 (pg-error (condition)
                   (and (string= "42601" (pg-error-sqlstate condition))
                        (= 10 (pg-error-position condition)))))
               sql))))

(rove:deftest scanned-integers-respect-token-boundaries-and-radix
    (dolist (case '(("123" :integer 123) ("1_234" :integer 1234)
                    ("0xFF" :integer 255) ("0x_F_F" :integer 255)
                    ("0o77" :integer 63) ("0o_7_7" :integer 63)
                    ("0b101" :integer 5) ("0b_1_0_1" :integer 5)
                    ("1_2.3_4e-5" :numeric "1_2.3_4e-5")
                    ("9223372036854775808" :integer 9223372036854775808)))
      (destructuring-bind (token kind value) case
        (let ((sql (concatenate 'string "( " token ", 99)")))
          (rove:ok (equal (list kind value (+ 2 (length token)))
                          (multiple-value-list (scan-sql-number sql 2)))
                   token))))
  (dolist (token '("12__3" "0x__1" "0b_2" "99_" "123suffix"))
    (rove:ok (handler-case (progn (scan-sql-number (concatenate 'string "( " token) 2) nil)
               (pg-error (condition)
                 (and (string= "42601" (pg-error-sqlstate condition))
                      (= 3 (pg-error-position condition)))))
             token)))

(rove:deftest token-payload-and-offset-boundaries
    (dolist (pos '(0 1073741823 1073741824))
      (dolist (value '(0 2147483647 2147483648 9223372036854775808 "," "." ";"))
        (let* ((kind (if (integerp value) :integer :punct))
               (token (make-token :kind kind :value value :pos pos)))
          (rove:ok (and (eq kind (token-kind token))
                        (equal value (token-value token))
                        (= pos (token-pos token))
                        (not (token-quoted-p token)))))))
  ;; Only the type modifier is structural, even with identical literals.
  (let ((tokens (tokenize "select 7::numeric(7), 7")))
    (rove:ok (string= "select $1 :: numeric ( 7 ) , $2"
                      (normalized-statement-text tokens (1- (length tokens)) (list (svref tokens 5)))))))

(rove:deftest punctuation-follows-leading-dot-number-detection
    (let ((tokens (tokenize "(.5,[.]) ;")))
      (rove:ok (equal '(:punct :numeric :punct :punct :punct :punct :punct :punct :eof)
                      (map 'list #'token-kind tokens)))
      (rove:ok (equal '("(" ".5" "," "[" "." "]" ")" ";" nil)
                      (map 'list #'token-value tokens)))
      (rove:ok (equal '(0 1 3 4 5 6 7 9 10) (map 'list #'token-pos tokens)))))

(rove:deftest generated-numeric-literal-roundtrip
    (unit-check-property 'numeric-literal-roundtrip))

(rove:deftest generated-numeric-text-roundtrip
    (unit-check-property 'numeric-text-retains-coefficient-and-scale))

(rove:deftest grouped-aggregate-filter-transition-input
    (let* ((filter '(:col 1 :type :bool))
           (descriptors (list (list :kind :count :aggregate-filter filter)
                              (list :kind :array-agg :type :int4-array
                                    :input '(:col 2 :type :int4)
                                    :aggregate-filter filter)))
           (scratch (make-array 2 :initial-element +null+))
           (states (make-aggregate-transition-states descriptors)))
      (unwind-protect
           (progn
             ;; These rejected rows have no argument column to evaluate.
             (dolist (row (list (vector nil) (vector +null+)
                                (vector t +null+) (vector t 42)))
               (let* ((inputs (aggregate-input-row row nil descriptors scratch))
                      (encoded (with-output-to-string (stream)
                                 (query-spill-write-value stream inputs)))
                      (decoded (with-input-from-string (stream encoded)
                                 (query-spill-decode (read stream)))))
                 (step-aggregate-transition-states states descriptors decoded 0)))
             (let ((result (aggregate-transition-results states descriptors)))
               (rove:ok (= (aref result 0) 2))
               (rove:ok (equalp (sql-array-elements (aref result 1))
                                (vector +null+ 42)))))
        (close-aggregate-transition-states states))))
