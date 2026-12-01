;;;; analyze-query-expressions.lisp -- Parameters, column references, grouping, and SELECT targets.

(in-package #:pg)

(defvar *query-parameter-values* nil)

(defun query-parameter-slot (index vector)
  (unless (and (integerp index) (<= 1 index) (vectorp vector) (<= index (length vector)))
    (ereport "42P02" "there is no parameter $~a" index))
  (aref vector (1- index)))

(defun analyze-constant-expression (expr)
  (let ((v (second expr)))
    (cond
      ((eq v +null+) (list :const v :type :text :typmod -1))
      ((integerp v)
       (list :const v
             :type (cond ((<= +int4-min+ v +int4-max+) :int4)
                         ((<= +int8-min+ v +int8-max+) :int8)
                         (t :numeric))
             :typmod -1))
      ((stringp v) (list :const v :type :text :typmod -1))
      (t (list :const v :type :text :typmod -1)))))

(defvar *sql-routine-parse-context* nil
  "Routine whose named arguments are in scope during SQL body analysis.")

(defstruct plpgsql-variable name type typmod value argument-slot constant-p)

(defvar *plpgsql-execution-p* nil)

(defvar *plpgsql-variables* nil)

(defun analyze-routine-column-fallback (expr table)
  (let* ((routine *sql-routine-parse-context*)
         (qualifier (and (third expr) (second expr)))
         (name (or (third expr) (second expr)))
         (slot (and routine (or (null qualifier) (equal qualifier (pg-routine-name routine)))
                    (position name (pg-routine-argument-names routine) :test #'equal)))
         (variable (when *plpgsql-execution-p*
                     (if qualifier
                         (when slot (find slot *plpgsql-variables* :key #'plpgsql-variable-argument-slot))
                         (find name *plpgsql-variables* :key #'plpgsql-variable-name :test #'equal))))
         (fallback
           (cond (variable (list :const (plpgsql-variable-value variable) :explicit-cast t
                                 :type (plpgsql-variable-type variable) :typmod (plpgsql-variable-typmod variable)))
                 (slot (list :parameter (1+ slot) :type (nth slot (pg-routine-argument-types routine)) :typmod -1)))))
    (if fallback
        (handler-case
            (let ((resolved (analyze-column-expression expr table)))
              (when *plpgsql-execution-p*
                (ereport "42702" "column reference \"~a\" is ambiguous" name))
              resolved)
          (pg-error (condition)
            (unless (member (pg-error-sqlstate condition) '("42703" "42P01") :test #'equal)
              (error condition))
            fallback))
        (analyze-column-expression expr table))))

(defun analyze-column-expression (expr table)
  (let ((name (if (third expr) (third expr) (second expr)))
        (qualifier (and (third expr) (second expr))))
    (cond
      ((typep table 'select-scope)
       (resolve-select-column table qualifier name))
      (t
       (when (and (null table) qualifier)
         (ereport "42P01" "missing FROM-clause entry for table \"~a\"" qualifier))
       (unless table
         (ereport "42703" "column \"~a\" does not exist" name))
       (let ((col (find-column table name)))
         (unless col
           (ereport "42703" "column \"~a\" does not exist" name))
         (list :col (pg-column-attnum col)
               :type (pg-column-type col)
               :typmod (pg-column-typmod col)
               :notnull (pg-column-notnull col)
               :table-oid (pg-class-oid table)
               :attnum (pg-column-attnum col)))))))

(defun report-unresolved-query-parameter (index)
  (ereport "42P18" "could not determine data type of parameter $~a" index))

(declaim (inline analyze-column-in-context))

(defun analyze-column-in-context (expr table)
  (if (or *sql-routine-parse-context* *plpgsql-execution-p*)
      (analyze-routine-column-fallback expr table)
      (analyze-column-expression expr table)))

(defun analyze-expr (expr table)
  "Resolve column references and annotate expression types."
  (case (first expr)
    (:parameter
     (let ((type (query-parameter-slot (second expr) *query-parameter-types*)))
       (unless type (report-unresolved-query-parameter (second expr)))
       (list :parameter (second expr) :type type :typmod -1)))
    (:sublink (analyze-sublink expr table))
    (:window (analyze-window-call expr table))
    (:const
     (let ((constant (analyze-constant-expression expr)))
       (when (and *view-constant-sources* (stringp (second expr)))
         (setf (gethash constant *view-constant-sources*) expr
               (gethash (second constant) *view-constant-sources*) expr))
       constant))
    (:view-bound-constant (copy-list (second expr)))
    (:view-unresolved-regclass
     (list :const (second expr) :type :text :typmod -1 :explicit-cast t
           :view-missing-regclass-oid (third expr)))
    (:view-bound-nonsequence
     (let* ((oid (third expr))
            (table (or (find-table-by-oid oid) (lookup-sql-system-relation oid)))
            (index (unless table (find-index-by-oid oid)))
            (name (cond (table (pg-class-name table)) (index (pg-index-name index)))))
       (unless name (ereport "42P01" "view references missing relation with OID ~d" oid))
       (list :const name :type :text :typmod -1 :explicit-cast t :view-nonsequence-oid oid
             :view-regclass-literal (when (fourth expr) (format nil "~d" oid)))))
    (:view-bound-sequence
     (destructuring-bind (tag name oid &optional numeric-oid) expr
       (declare (ignore tag))
       (multiple-value-bind (resolved sequence) (check-sequence-function-relation name t)
         (unless (eql oid (pg-sequence-oid sequence))
           (ereport "42P01" "view references missing sequence with OID ~d" oid))
         (list :const resolved :type :text :typmod -1 :explicit-cast t
               :view-sequence-oid oid
               :view-regclass-literal (when numeric-oid (format nil "~d" numeric-oid))))))
    ;; The executor builds this node from an already typed parent key.
    (:foreign-key-datum (list :const (second expr) :type (third expr) :typmod -1))
    (:numeric-literal
     (list :const (sql-numeric-input (second expr)) :type :numeric :typmod -1))
    (:bit-literal
     (list :const (sql-bit-input (second expr)) :explicit-cast t :type :bit :typmod -1))
    (:coalesce (analyze-coalesce-expression expr table))
    (:case (analyze-case-expression expr table))
    (:array-literal (analyze-array-literal expr table))
    (:array-subscript (analyze-array-subscript expr table))
    (:array-slice (analyze-array-slice expr table))
    ((:any :all) (analyze-any-expression expr table))
    (:cast (analyze-cast-expression expr table))
    (:record-field (analyze-record-field expr table))
    (:single-record
     (let ((call (analyze-expr (second expr) table)))
       (if (eq (first call) :set-func) call
           (cons :single-record (cdr call)))))
    (:bool
     (list :bool (second expr) :type :bool :typmod -1))
    (:column (analyze-column-in-context expr table))
    (:whole-row (resolve-select-whole-row table (second expr)))
    (:binop (analyze-binop-expression expr table))
    (:unary
     (let ((e (analyze-expr (third expr) table)))
       (when (member (second expr) '("@" "|/" "||/") :test #'string=)
         ;; parse_oper.c's left_oper selects a pg_operator candidate before coercion;
         ;; operand analysis comes first, and input conversion precedes execution.
         (unless (or (in-unknown-constant-p e)
                     (member (expr-type e) '(:int2 :int4 :int8 :numeric :float4 :float8)))
           (report-operator-resolution-error (second expr) (list e)))
         ;; Share function coercion while retaining operator identity for grouping.
         (let ((operand (if (string= (second expr) "@")
                            (first (third (analyze-basic-numeric-function "abs" (list e))))
                            (coerce-common-expression e :float8))))
           (return-from analyze-expr
             (list :unary (second expr) operand :type (expr-type operand) :typmod -1))))
       (when (string= (second expr) "~")
         (when (in-unknown-constant-p e)
           (report-operator-resolution-error "~" (list e) t))
         (unless (member (expr-type e) '(:int2 :int4 :int8))
           (report-operator-resolution-error (second expr) (list e)))
         (return-from analyze-expr
           (list :unary "~" e :type (expr-type e) :typmod -1)))
       (unless (string= (second expr) "-")
         (ereport "42883" "operator does not exist: ~a ~a" (second expr) (typed-arg-name e)))
       (when (or (sql-array-element-type (expr-type e))
                 (member (expr-type e) '(:char :int2vector :oid :pg-lsn :bit :timestamptz :timestamp :date :time :timetz)))
         (ereport "42883" "unary operator does not exist for ~a" (expr-type e)))
       (list :unary (second expr) e
             :type (expr-type e) :typmod (expr-typmod e))))
    ((:and :or :not) (analyze-boolean-expression expr table))
    (:in (analyze-in-expression expr table))
    (:is-null
     (list :is-null (analyze-expr (second expr) table) (third expr)
           :type :bool :typmod -1))
    (:is-bool
     (list :is-bool (coerce-boolean-expression (analyze-expr (second expr) table) "IS")
           (third expr)
           (fourth expr) :type :bool :typmod -1))
    (:func (if (raw-aggregate-kind expr)
               (progn
                 (when (getf (cdddr expr) :call-distinct)
                   (ereport "0A000" "DISTINCT function arguments are not supported"))
                 (when (getf (cdddr expr) :call-order)
                   (ereport "0A000" "aggregate ORDER BY is not supported"))
                 (analyze-aggregate-call expr table))
               ;; Lookup must fail before rejecting decorations on a scalar match.
               (let ((result (analyze-function-expression expr table)))
                 (when (getf (cdddr expr) :call-distinct)
                   (ereport "42809" "DISTINCT specified, but ~a is not an aggregate function"
                            (if (getf (cdddr expr) :schema)
                                (format nil "~a.~a" (getf (cdddr expr) :schema) (second expr))
                                (second expr))))
                 (when (getf (cdddr expr) :call-order)
                   (ereport "42809" "ORDER BY specified, but ~a is not an aggregate function"
                            (if (getf (cdddr expr) :schema)
                                (format nil "~a.~a" (getf (cdddr expr) :schema) (second expr))
                                (second expr))))
                 result)))
    (:count-star
     (analyze-aggregate-call expr table))
    (t
     (ereport "XX000" "cannot analyze expression ~a" expr))))

(defun cast-target-default-name (ast)
  ;; Preserve a stronger inner expression label before falling back to the type.
  "A cast supplies a weak type label; a column/function label takes precedence."
  (let ((argument (second ast)))
    (loop while (eq (first argument) :cast) do (setf argument (second argument)))
    (case (first argument)
      (:func (second argument))
      ((:column :count-star :coalesce :window :array-literal) (target-default-name argument))
      (t (if (eq (third ast) :pg-lsn) "pg_lsn"
             (string-downcase (symbol-name (or (sql-array-element-type (third ast)) (third ast)))))))))

(defun target-default-name (ast)
  (case (first ast)
    ((:window :array-subscript :array-slice) (target-default-name (second ast)))
    (:column
     (if (third ast) (third ast) (second ast)))
    (:array-literal "array")
    (:coalesce "coalesce")
    (:case "case")
    (:count-star "count")
    (:func (second ast))
    (:record-field (third ast))
    (:cast (cast-target-default-name ast))
    (:view-bound-constant (third ast))
    (t "?column?")))

(defun analyze-target (target table)
  (let* ((ast (getf target :expr))
         (alias (getf target :alias))
         (resolved (let ((*select-set-functions-allowed-p* t)) (analyze-expr ast table)))
         (direct-column (loop for expression = resolved then (third expression)
                              while (eq (first expression) :outer-ref)
                              finally (return (and (eq (first expression) :col) expression))))
         (type (expr-type resolved))
         (typmod (expr-typmod resolved))
         (name (or alias (subquery-default-name resolved)
                   (target-default-name ast))))
    (list :expr resolved
          :name name
          :type type
          :typmod typmod
          :table-oid (if direct-column
                         (or (getf direct-column :table-oid) 0)
                         0)
          :attnum (if direct-column
                      (or (getf direct-column :attnum)
                          (second direct-column))
                      0))))

(defun select-column-target (column)
  (let ((expr (select-column-expr column)))
    (list :expr expr
          :name (select-column-name column)
          :type (select-column-type column)
          :typmod (select-column-typmod column)
          :table-oid (select-column-table-oid column)
          :attnum (select-column-attnum column))))

(defun sql-composite-call-fields (raw)
  (when (eq (first raw) :single-record)
    (return-from sql-composite-call-fields (sql-composite-call-fields (second raw))))
  (unless (eq (first raw) :func)
    (ereport "42809" "expression is not a supported composite type"))
  (let ((name (builtin-function-name (second raw) (getf (cdddr raw) :schema))))
    (or (scalar-builtin-record-fields (first (gethash name *scalar-builtin-descriptors*)))
        (ereport "42809" "expression is not a supported composite type"))))

(defun qualified-star-targets (qualifier scope)
  (multiple-value-bind (relation depth) (resolve-select-qualified-relation scope qualifier)
    (loop for column in (select-relation-columns relation)
          for target = (select-column-target column)
          do (setf (getf target :expr) (select-outer-reference (getf target :expr) depth))
          collect target)))

(defun analyze-from-function-target (target scope)
  "Analyze one FROM call and build typed scalar or fixed-descriptor fields.
Set-returning calls must be at the top level of this query's FROM call.
Dynamic records without fields are unsupported. Query-level aggregate and window
checks still apply."
  (let* ((analyzed (analyze-target (list :expr (second (getf target :expr))
                                         :alias (getf target :function-alias)) scope))
         (call (getf analyzed :expr)))
    (when (if (eq (first call) :set-func)
              (some #'analyzed-expression-contains-set-p (third call))
              (analyzed-expression-contains-set-p call))
      (ereport "0A000" "set-returning functions must appear at top level of FROM"))
    (when (and (eq (first call) :set-func) (getf (cdddr call) :routine-signature))
      (setf (getf (cdddr call) :materialize-routine-set-p) t))
    (if (eq (expr-type call) :record)
        (let ((fields (getf (cdddr call) :fields))
              (record (if (eq (first call) :set-func) call (cons :single-record (cdr call)))))
          (unless fields
            (ereport "42809" "function result has no supported record descriptor"))
          (loop for (name type) in fields for position from 0
                collect (list :expr (list :record-field record position :type type :typmod -1)
                              :name name :type type :typmod -1 :table-oid 0 :attnum 0)))
        (progn
          (when (and (eq (first call) :set-func)
                     (getf (cdddr call) :routine-signature)
                     (getf (cdddr call) :fields))
            (setf (getf analyzed :name) (caar (getf (cdddr call) :fields))))
          (setf (getf analyzed :scalar-function-p) t
                (getf analyzed :table-oid) 0
                (getf analyzed :attnum) 0)
          (list analyzed)))))

(defun expand-select-targets (targets scope)
  "Expand records before analysis, as C ExpandRowReference does with FieldSelect."
  (loop for target in targets for raw = (getf target :expr)
        append
        (cond
          ((eq (first raw) :whole-row)
           (qualified-star-targets (second raw) scope))
          ((getf target :qualified-star)
           (qualified-star-targets (getf target :qualified-star) scope))
          ((getf target :star)
           (cond ((typep scope 'select-scope)
                  (mapcar #'select-column-target (select-scope-columns scope)))
                 (scope
                  (mapcar #'select-column-target
                          (select-relation-columns
                           (make-select-relation :table scope :width (length (pg-class-columns scope))))))
                 (t (ereport "42601" "SELECT * requires a FROM clause"))))
          ((eq (first raw) :from-function)
           (analyze-from-function-target target scope))
          ((eq (first raw) :record-expand)
           (loop for (name type) in (sql-composite-call-fields (second raw))
                 collect (list :expr (list :record-field
                                           (if (getf (cddr raw) :once)
                                               (list :single-record (copy-tree (second raw)))
                                               (copy-tree (second raw))) name)
                               :alias name)))
          (t (list target)))))

(defun analyzed-expression-contains-set-p (form &key include-single-record)
  "Check for a local SRF, optionally including scalar records lifted by ProjectSet."
  (some-local-plan-expression
   (lambda (node walk)
     (declare (ignore walk))
     (values (or (eq (first node) :set-func)
                 (and include-single-record (eq (first node) :single-record)))
             (member (first node) '(:subplan :outer-ref))))
   form))

(defun analyze-publication-table-call (name candidates arguments variadic)
  "Pack the text variadic input before constructing the registered record call."
  (check-record-set-call-context)
  (when (some #'analyzed-expression-contains-set-p arguments)
    (ereport "0A000" "nested set-returning functions are not supported"))
  (let* ((filtered
           (and (not variadic) (= 2 (length arguments))
                (or (eq (expr-type (first arguments)) :text-array)
                    (and (in-unknown-constant-p (first arguments))
                         (eq (second (first arguments)) +null+)
                         (member (expr-type (second arguments)) '(:oid :int2 :int4 :int8))))))
         (array
           (cond
             (filtered (if (eq (expr-type (first arguments)) :text-array)
                           (first arguments)
                           (list :const +null+ :type :text-array :typmod -1)))
             (variadic
              (unless (= 1 (length arguments))
                (ereport "42883" "function ~a(~a) does not exist" name (call-signature arguments)))
              (let ((argument (first arguments)))
                (cond ((eq (expr-type argument) :text-array) argument)
                      ((and (in-unknown-constant-p argument) (eq (second argument) +null+))
                       (list :const +null+ :type :text-array :typmod -1))
                      (t (ereport "42883" "function ~a(~a) does not exist" name (call-signature arguments))))))
             (t
              (unless arguments (ereport "42883" "function ~a() does not exist" name))
              (unless (every (lambda (argument) (member (expr-type argument) '(:text :varchar :name)))
                             arguments)
                (ereport "42883" "function ~a(~a) does not exist" name (call-signature arguments)))
              (list :array arguments :type :text-array :typmod -1)))))
    (let ((inputs (if filtered (list array (coerce-catalog-oid-argument (second arguments) name))
                      (list array))))
      (let ((call (make-record-set-call
                   (scalar-builtin-for-evaluation candidates (length inputs) (first inputs))
                   inputs)))
        (unless filtered
          (setf (getf (cdddr call) :variadic) t))
        call))))

(defun analyze-record-field (raw scope)
  (let* ((operand (let ((*select-live-whole-row-fields-p* nil))
                    (analyze-expr (second raw) scope)))
         (outer-p (eq (first operand) :outer-ref))
         (record (if outer-p (third operand) operand))
         (fields (getf (cdddr record) :fields))
         (position (position (third raw) fields :key #'first :test #'string=)))
    (unless (eq (expr-type record) :record)
      (ereport "42809" "expression is not a composite type"))
    (unless position (ereport "42703" "record has no field \"~a\"" (third raw)))
    ;; A selected whole-row field is an ordinary attribute reference.
    (if (eq (first record) :whole-row)
        (select-outer-reference (nth position (third record)) (if outer-p (second operand) 0))
        (list :record-field operand position :type (second (nth position fields)) :typmod -1))))

(defun analyze-expanded-target (target scope)
  "Keep already analyzed star columns, including merged JOIN USING expressions."
  (if (getf target :type) (copy-list target) (analyze-target target scope)))

(defun analyze-targets (targets table)
  (mapcar (lambda (target) (analyze-expanded-target target table))
          (expand-select-targets targets table)))

(defun analyzed-expression-identical-p (left right)
  "Compare executable expressions while preserving aggregate transition slots."
  ;; ProjectSet sharing must not merge distinct volatile aggregate transitions.
  (cond ((and (sql-jsonb-p left) (sql-jsonb-p right))
         (string= (sql-jsonb-output left) (sql-jsonb-output right)))
        ((and (sql-decimal-p left) (sql-decimal-p right))
         (and (= (sql-decimal-scale left) (sql-decimal-scale right))
              (= (sql-decimal-coefficient left) (sql-decimal-coefficient right))))
        ((and (sql-expression-key-p left) (sql-expression-key-p right))
         (equal (sql-expression-key-value left) (sql-expression-key-value right)))
        ((and (consp left) (consp right))
         (and (analyzed-expression-identical-p (car left) (car right))
              (analyzed-expression-identical-p (cdr left) (cdr right))))
        (t (equal left right))))

(defun prepare-select-project-set (targets order input-width distinct-p)
  "Match C's intermediate ProjectSet deduplication when SRFs need projection."
  (let* ((calls (make-array 0 :adjustable t :fill-pointer 0))
         (share-calls-p
           (some (lambda (expression)
                   (and (not (eq (first expression) :set-func))
                        (analyzed-expression-contains-set-p expression)))
                 (append (mapcar (lambda (target) (getf target :expr)) targets)
                         (unless distinct-p (mapcar #'car order))))))
    (labels ((lift (form reuse-p)
               (cond
                 ((atom form) form)
                 ((member (first form) '(:set-func :single-record))
                  (let ((position
                          (and (or reuse-p share-calls-p (eq (first form) :single-record))
                               (or (position form calls :test #'eq)
                                   (position form calls :test #'analyzed-expression-identical-p)))))
                    (unless position
                      (setf position (length calls))
                      (vector-push-extend form calls))
                    (list :col (+ input-width position 1) :type (expr-type form)
                          :typmod -1 :table-oid 0 :attnum 0 :set-function-expression form)))
                 ((member (first form) '(:subplan :outer-ref)) form)
                 (t (map-local-expression-operands
                     (lambda (operand) (lift operand reuse-p)) form)))))
      (let* ((result-targets
               (mapcar (lambda (target)
                         (let ((copy (copy-list target)))
                           (setf (getf copy :expr) (lift (getf copy :expr) nil))
                           copy))
                       targets))
             (result-order
               (if distinct-p order
                   (mapcar
                    (lambda (item)
                      (let* ((position
                               (or (position (car item) targets
                                             :key (lambda (target) (getf target :expr)) :test #'eq)
                                   (position (car item) targets
                                             :key (lambda (target) (getf target :expr))
                                             :test #'selected-expression-equal-p)))
                             (expression (if position
                                             (list :sort-output (1+ position)
                                                   :type (getf (nth position result-targets) :type)
                                                   :typmod (getf (nth position result-targets) :typmod))
                                             (lift (car item) t))))
                        (cons expression (cdr item))))
                    order))))
        (values result-targets result-order (coerce calls 'list))))))

(defun same-group-column-p (left right)
  "Compare resolved columns by identity, ignoring incidental nullability."
  (when (and (eq (first left) :outer-ref) (eq (first right) :outer-ref))
    (return-from same-group-column-p
      (and (= (second left) (second right))
           (same-group-column-p (third left) (third right)))))
  (and (eq (first left) :col)
       (eq (first right) :col)
       (= (second left) (second right))
       (eq (expr-type left) (expr-type right))
       (= (expr-typmod left) (expr-typmod right))
       (= (or (getf left :table-oid) 0)
          (or (getf right :table-oid) 0))
       (= (or (getf left :attnum) 0)
          (or (getf right :attnum) 0))))

(defun group-column-position (expr group-keys)
  (position expr group-keys :test #'same-group-column-p))

(defun json-equality-or-order-error (type ordering-p)
  (ereport "42883" "could not identify an ~a operator for type ~a"
           (if ordering-p "ordering" "equality")
           (if (eq type :json-array) "json[]" "json")))

(defun analyze-group-keys (group-asts scope &optional targets)
  "Resolve a GROUP BY list and keep its first occurrence of each column."
  (let ((keys '()))
    (dolist (ast group-asts)
      ;; Diagnose unsupported JSON equality even when GROUP BY uses an ordinal.
      (when (and targets (eq (first ast) :const) (integerp (second ast))
                 (<= 1 (second ast) (length targets)))
        (let* ((target-expr (getf (nth (1- (second ast)) targets) :expr))
               (type (and target-expr (expr-type (analyze-expr target-expr scope)))))
          (when (member type '(:json :json-array))
            (json-equality-or-order-error type nil))))
      (let ((expr (analyze-expr ast scope)))
        (when (member (expr-type expr) '(:json :json-array))
          (json-equality-or-order-error (expr-type expr) nil))
        (unless (or (eq (first expr) :col)
                    (and (eq (first expr) :outer-ref) (eq (first ast) :column)))
          (ereport "0A000" "GROUP BY currently supports column references only"))
        (unless (group-column-position expr keys)
          (push expr keys))))
    (nreverse keys)))

(defun aggregate-output-ref (position type)
  "Reference the internal row produced by an aggregate plan."
  (list :col position :type type :typmod -1
        :table-oid 0 :attnum position))

(defun aggregate-row-independent-expression-p (expr)
  "True when an analyzed expression does not depend on an input row."
  (not (expression-contains-column-p expr)))

(defvar *select-aggregate-analysis* nil)

(defvar *aggregate-order-mode* nil)

(defun raw-aggregate-kind (form)
  (cond ((and (consp form) (eq (first form) :count-star)) :count)
        ((and (consp form) (eq (first form) :func)
              (or (null (getf (cdddr form) :schema))
                  (string= (getf (cdddr form) :schema) "pg_catalog")))
         (cond ((string= (second form) "array_agg") :array-agg)
               ((string= (second form) "json_agg") :json-agg)
               ((string= (second form) "sum") :sum)
               ((string= (second form) "count") :count-expr)
               ((string= (second form) "min") :min)
               ((string= (second form) "max") :max)
               ((string= (second form) "avg") :avg)))))

(defun contains-aggregate-p (form)
  ;; Walk the full call, including ORDER BY expressions stored in its plist.
  (and (consp form)
       (if (member (first form) '(:sublink :window))
           (contains-aggregate-p (fourth form))
           (or (raw-aggregate-kind form)
               (contains-aggregate-p (car form))
               (contains-aggregate-p (cdr form))))))

(defun scalar-builtin-family-volatility (name)
  "Return the most restrictive known volatility and whether NAME is registered.
An unclassified overload prevents folding and sharing. A volatile overload
still requires deferred sort projection."
  (let ((builtins (gethash name *scalar-builtin-descriptors*))
        (volatility :immutable))
    (unless builtins (return-from scalar-builtin-family-volatility (values nil nil)))
    (dolist (builtin builtins (values volatility t))
      (ecase (scalar-builtin-volatility builtin)
        (:volatile (return (values :volatile t)))
        ((nil) (setf volatility nil))
        (:stable (when volatility (setf volatility :stable)))
        (:immutable)))))

(defun analyzed-function-volatile-p (name)
  "Treat unclassified calls as volatile for aggregate and CTE planning."
  (not (member (scalar-builtin-family-volatility name) '(:immutable :stable))))

(defun analyzed-expression-volatile-p (form)
  "Only known stable or immutable builtins may share an aggregate transition."
  (some-local-plan-expression
   (lambda (node walk)
     (declare (ignore walk))
     (or (eq (first node) :subplan)
         (and (eq (first node) :func) (analyzed-function-volatile-p (second node)))))
   form))

(defun analyze-aggregate-input (raw scope kind)
  "Resolve supported pg_aggregate signatures before transition setup."
  (when (find :named-arg (third raw) :key (lambda (argument) (and (consp argument) (first argument))))
    (ereport "0A000" "aggregates cannot use named arguments"))
  (when (eq kind :count) (return-from analyze-aggregate-input (values nil :int8)))
  (unless (= 1 (length (third raw)))
    (ereport "42883" "function ~a requires one argument" (second raw)))
  (let* ((*inside-aggregate-input-p* t)
         (argument (analyze-expr (first (third raw)) scope))
         (type (expr-type argument)))
    (when (and (member kind '(:sum :avg :array-agg)) (in-unknown-constant-p argument))
      (ereport "42725" "function ~a(unknown) is not unique" (second raw)))
    (ecase kind
      (:count-expr (values argument :int8))
      ((:min :max)
       (unless (member type '(:int2 :int4 :int8 :numeric :float4 :float8 :text :varchar :name :oid :pg-lsn :timestamptz :timestamp :date :time :timetz :interval))
         (ereport "42883" "function ~a(~a) does not exist" (second raw) (typed-arg-name argument)))
       (values argument (if (member type '(:varchar :name)) :text type)))
      (:json-agg
       (check-json-conversion-input argument)
       (values argument :json))
      (:array-agg
       (unless (member type '(:text :json))
         (ereport "0A000" "array_agg currently supports text and json input"))
       (values argument (sql-array-type type)))
      ((:sum :avg)
       (unless (member type '(:int2 :int4 :int8 :numeric :float4 :float8 :interval))
         (ereport "42883" "function ~a(~a) does not exist" (second raw) (typed-arg-name argument)))
       (values argument (cond ((eq type :interval) :interval)
                              ((and (eq kind :sum) (member type '(:int2 :int4))) :int8)
                              ((and (eq kind :sum) (member type '(:float4 :float8))) type)
                              ((member type '(:float4 :float8)) :float8)
                              (t :numeric)))))))

(defun analyze-aggregate-call (raw scope)
  ;; Semantic ownership follows referenced levels, not merely the syntactic query.
  (unless *select-aggregate-analysis*
    (ereport "42803" "aggregate functions are not allowed in this expression"))
  (when (and (null *select-analysis-frame*) *inside-aggregate-input-p*)
    (ereport "42803" "aggregate function calls cannot be nested"))
  (let ((kind (raw-aggregate-kind raw))
        (frame *select-analysis-frame*))
    (multiple-value-bind (input type)
        (let ((old (and frame (getf frame :inside-input))))
          (unwind-protect
               (progn
                 (when frame (setf (getf frame :inside-input) t))
                 (analyze-aggregate-input raw scope kind))
            (when frame (setf (getf frame :inside-input) old))))
      (let* ((depth (aggregate-input-owner-depth input))
             (owner (loop with current = frame repeat depth
                          do (setf current (getf current :parent))
                          finally (return current)))
             (analysis (or owner *select-aggregate-analysis*)))
        (when (and owner (not (member (getf owner :kind) '(:select-target :order-by :having))))
          (ereport "42803" "aggregate functions are not allowed in this expression"))
        (when (and owner (getf owner :inside-input))
          (ereport "42803" "aggregate function calls cannot be nested"))
        (when (plusp depth)
          (setf input (rebase-aggregate-input input depth)))
        (let* ((descriptors (getf analysis :descriptors))
               (existing
                 (when (or (eq *aggregate-order-mode* :existing-only)
                           (not (analyzed-expression-volatile-p input)))
                   (position-if (lambda (descriptor)
                                  (and (eq kind (getf descriptor :kind))
                                       (selected-expression-equal-p input (getf descriptor :input))))
                                descriptors)))
               (index (or existing (length descriptors))))
          (when (and (eq *aggregate-order-mode* :existing-only) (null existing))
            (ereport "42803" "aggregate is not present in the SELECT list"))
          (unless existing
            (vector-push-extend (list :kind kind :input input :type type :source-expr raw) descriptors))
          (let ((reference (append (aggregate-output-ref
                                    (+ (length (getf analysis :group-keys)) index 1) type)
                                   (list :aggregate-output t
                                         :aggregate-key
                                         (make-sql-expression-key
                                          :value (list :aggregate kind type
                                                       (subquery-semantic-key input)))))))
            (if (zerop depth) reference
                (list :outer-ref depth reference :type type :typmod -1))))))))

(defun aggregate-expression-signature (form descriptors)
  "Compare semantic aggregate identities independently of their result slots."
  (cond
    ((atom form) form)
    ((eq (first form) :outer-ref) form)
    ((and (eq (first form) :col) (getf (cddr form) :aggregate-output))
     (let* ((offset (length (getf *select-aggregate-analysis* :group-keys)))
            (descriptor (aref descriptors (- (second form) offset 1))))
       (list :aggregate (getf descriptor :kind) (getf descriptor :input))))
    (t (map-local-expression-operands
        (lambda (operand) (aggregate-expression-signature operand descriptors)) form))))

(defun aggregate-input-column-name (expression scope)
  (if (typep scope 'select-scope)
      (let ((column
              (find expression
                    (append (select-scope-columns scope)
                            (mapcan #'select-relation-columns (select-scope-relations scope)))
                    :key #'select-column-expr :test #'same-group-column-p)))
        (and column (select-column-name column)))
      (when scope
        (pg-column-name (aref (pg-class-columns scope) (1- (second expression)))))))

(defun rewrite-aggregate-columns (form group-keys &optional scope)
  "Rebase grouped input Vars while leaving lifted aggregate result slots intact."
  (cond
    ((atom form) form)
    ((member (first form) '(:outer-ref :window-ref)) form)
    ((eq (first form) :subplan)
     (rewrite-subplan-group-columns form group-keys scope))
    ((eq (first form) :whole-row)
     (ereport "42803"
              "whole-row reference must appear in the GROUP BY clause or be used in an aggregate function"))
    ((eq (first form) :col)
     (if (getf (cddr form) :aggregate-output)
         form
         (let ((position (group-column-position form group-keys)))
           (unless position
             (ereport "42803"
                      "column \"~a\" must appear in the GROUP BY clause or be used in an aggregate function"
                      (or (aggregate-input-column-name form scope) "?column?")))
           (aggregate-output-ref (1+ position) (expr-type form)))))
    (t (map-local-expression-operands
        (lambda (operand) (rewrite-aggregate-columns operand group-keys scope)) form))))

(defun analyze-aggregate-targets (raw-targets scope group-keys)
  "Analyze targets with query-owned descriptors, or a fresh standalone aggregate context."
  (let* ((*select-aggregate-analysis*
           (or *select-aggregate-analysis*
               (list :group-keys group-keys
                     :descriptors (make-array 0 :adjustable t :fill-pointer 0))))
         (descriptors (getf *select-aggregate-analysis* :descriptors))
         (targets
           (loop for target in (expand-select-targets raw-targets scope)
                 for before = (length descriptors)
                 for analyzed = (analyze-expanded-target target scope)
                 unless *defer-group-rewrite-p*
                   do (setf (getf analyzed :expr)
                            (rewrite-aggregate-columns (getf analyzed :expr) group-keys scope))
                 when (contains-aggregate-p (getf target :expr))
                   do (setf (getf analyzed :source-expr)
                            (aggregate-expression-signature (getf analyzed :expr) descriptors)
                            (getf analyzed :aggregate-index) before
                            (getf analyzed :table-oid) 0 (getf analyzed :attnum) 0)
                 collect analyzed)))
    (values targets (coerce descriptors 'list) descriptors)))

(defun selected-order-target-position (item targets)
  "Resolve SQL92 ordinals and aliases; otherwise let the caller analyze expressions."
  (let* ((raw (getf item :expr))
         (aliases (when (and (eq (first raw) :column) (null (third raw)))
                    (remove-if-not (lambda (target) (string= (second raw) (getf target :name)))
                                   targets))))
    (when (and (eq (first raw) :const) (integerp (second raw)))
      (unless (<= 1 (second raw) (length targets))
        (ereport "42P10" "ORDER BY position is not in select list"))
      (return-from selected-order-target-position (values (1- (second raw)) t)))
    (when (member (first raw) '(:const :bool))
      (ereport "42601" "non-integer constant in ORDER BY"))
    (when aliases
      (unless (every (lambda (target) (selected-target-equal-p (first aliases) target))
                     (rest aliases))
        (ereport "42702" "ORDER BY \"~a\" is ambiguous" (second raw)))
      (return-from selected-order-target-position
        (values (position (first aliases) targets :test #'eq) t)))
    (values nil nil)))

(defun analyze-order-expression (raw scope targets)
  "Reuse complete selected expressions, discarding only unused probe transitions."
  ;; A probe can add transitions or window descriptors; roll them back only when
  ;; the complete expression matches a target (parse_clause.c SQL99 matching).
  (let* ((key-targets *window-key-targets*)
         (contexts (if *select-analysis-frame*
                       (loop for frame = *select-analysis-frame* then (getf frame :parent)
                             while frame collect frame)
                       (list *select-aggregate-analysis*)))
         (snapshots (loop for context in (append contexts
                                                 (list (list :descriptors *select-window-functions*)
                                                       (list :descriptors *select-window-specifications*)))
                          for descriptors = (getf context :descriptors)
                          when (and descriptors (array-has-fill-pointer-p descriptors))
                            collect (cons descriptors (fill-pointer descriptors))))
         (expression (analyze-expr raw scope))
         (position (position expression targets
                             :key (lambda (target) (getf target :expr))
                             :test #'selected-expression-equal-p)))
    (if position
        (progn
          (setf *window-key-targets* key-targets)
          (dolist (snapshot snapshots)
            (setf (fill-pointer (car snapshot)) (cdr snapshot)))
          (getf (nth position targets) :expr))
        expression)))

(defun analyze-aggregate-order (order scope targets group-keys &optional descriptors allow-new)
  "Resolve selected and earlier hidden ORDER targets before adding transitions."
  ;; Deduplicate canonical EQ expressions, preserving distinct alias/ordinal slots.
  (let ((*select-set-functions-allowed-p* t)
        (*select-aggregate-analysis*
          (if *defer-group-rewrite-p* *select-analysis-frame*
              (list :group-keys group-keys :descriptors
                    (if (vectorp descriptors) descriptors (coerce descriptors 'vector)))))
        (*aggregate-order-mode* (if allow-new :allow-new :existing-only))
        (seen nil)
        (result nil))
    (dolist (item order (nreverse result))
      (let* ((expression
               (multiple-value-bind (position selected-p)
                   (selected-order-target-position item targets)
                 (if selected-p (getf (nth position targets) :expr)
                     (analyze-order-expression (getf item :expr) scope
                                               (append targets seen)))))
             (duplicate (find expression seen :key (lambda (target) (getf target :expr))
                                              :test #'eq)))
        (unless duplicate
          (push (list :expr expression) seen)
          (push (cons (if (or *defer-group-rewrite-p*
                              (nth-value 1 (selected-order-target-position item targets)))
                          expression
                          (rewrite-aggregate-columns expression group-keys scope))
                      (analyzed-order-direction item)) result))))))

(defun analyzed-order-direction (item)
  "Keep default ordering compact and mark explicit nondefault NULL placement."
  (let ((descending-p (getf item :desc)))
    (case (getf item :nulls)
      (:first (if descending-p t :asc-nulls-first))
      (:last (when descending-p :desc-nulls-last))
      (otherwise descending-p))))

(defun analyze-order (order table targets)
  ;; Earlier hidden ORDER targets also participate in SQL99 expression matching.
  (let ((*select-set-functions-allowed-p* t)
        (seen nil)
        (result nil))
    (dolist (item order (nreverse result))
      (let* ((expression
               (multiple-value-bind (position selected-p)
                   (selected-order-target-position item targets)
                 (if selected-p (getf (nth position targets) :expr)
                     (analyze-order-expression (getf item :expr) table
                                               (append targets seen)))))
             (duplicate (find expression seen :key (lambda (target) (getf target :expr))
                                              :test #'eq)))
        (unless duplicate
          (push (list :expr expression) seen)
          (push (cons expression (analyzed-order-direction item)) result))))))

(defun sql-type-category (type)
  (cond ((member type '(:int2 :int4 :int8 :oid :oid8 :numeric :float4 :float8)) :numeric)
        ((member type '(:date :time :timetz :timestamp :timestamptz)) :datetime)
        ((member type '(:text :varchar :name)) :string)
        ((or (eq type :int2vector) (sql-array-element-type type)) :array)
        ((member type '(:char :pg-node-tree)) :internal)
        (t type)))

(defun sql-implicit-coercion-p (source target)
  "The supported implicit pg_cast edges; explicit I/O casts are broader."
  (or (eq source target)
      (and (eq target :oid8) (member source '(:int2 :int4 :int8)))
      (and (eq source :int2vector) (sql-array-element-type target)
           (sql-implicit-coercion-p :int2 (sql-array-element-type target)))
      (and (sql-array-element-type source) (sql-array-element-type target)
           (sql-implicit-coercion-p (sql-array-element-type source)
                                    (sql-array-element-type target)))
      (member (list source target)
              '((:int2 :int4) (:int2 :int8) (:int2 :oid) (:int4 :int8) (:int4 :oid) (:int8 :oid)
                (:int2 :numeric) (:int4 :numeric) (:int8 :numeric)
                (:int2 :float4) (:int4 :float4) (:int8 :float4) (:numeric :float4)
                (:int2 :float8) (:int4 :float8) (:int8 :float8) (:numeric :float8)
                (:float4 :float8)
                (:date :timestamp) (:date :timestamptz) (:timestamp :timestamptz) (:time :timetz) (:time :interval)
                (:name :text) (:text :name) (:text :varchar)
                (:varchar :text) (:varchar :name)
                (:char :text) (:pg-node-tree :text))
              :test #'equal)))

(defun union-common-type (left right &optional (context "UNION"))
  (let* ((left-type (unless (in-unknown-constant-p (getf left :expr)) (getf left :type)))
         (right-type (unless (in-unknown-constant-p (getf right :expr)) (getf right :type)))
         (type (or left-type right-type :text)))
    (when (and left-type right-type (not (eq left-type right-type)))
      (unless (eq (sql-type-category left-type) (sql-type-category right-type))
        (ereport "42804" "~a types ~a and ~a cannot be matched" context left-type right-type))
      (when (and (not (member type '(:text :oid :bool)))
                 (sql-implicit-coercion-p left-type right-type)
                 (not (sql-implicit-coercion-p right-type left-type)))
        (setf type right-type)))
    (dolist (source (list left-type right-type))
      (when (and source (not (sql-implicit-coercion-p source type)))
        (ereport "42846" "~a could not convert type ~a to ~a" context source type)))
    (values type
            (if (and (eq left-type type) (eq right-type type)
                     (= (getf left :typmod) (getf right :typmod)))
                (getf left :typmod) -1))))

(defun union-input-expression (target slot type typmod)
  "Coerce projected arm values; resolve unknown constants during analysis."
  (let ((expression (getf target :expr))
        (source (getf target :type)))
    (cond
      ((in-unknown-constant-p expression)
       (record-view-temporal-constant
        (view-constant-source expression)
        (list :const (sql-cast-value (second expression) :text type -1)
              :type type :typmod -1 :explicit-cast t)))
      ((eq source type) (list :col slot :type type :typmod typmod))
      ((and (member source '(:text :varchar)) (member type '(:text :varchar)))
       (list :join-relabel (list :col slot :type source :typmod (getf target :typmod))
             :type type :typmod -1))
      (t (list :cast (list :col slot :type source :typmod (getf target :typmod))
               :type type :typmod -1)))))

(defun analyze-union-targets (left right)
  (unless (= (length left) (length right))
    (ereport "42601" "each UNION query must have the same number of columns"))
  (let ((targets nil) (left-input nil) (right-input nil))
    (loop for ltarget in left for rtarget in right for slot from 1
          do (multiple-value-bind (type typmod) (union-common-type ltarget rtarget)
               (push (list :name (getf ltarget :name) :type type :typmod typmod
                           :table-oid 0 :attnum 0
                           :expr (list :col slot :type type :typmod typmod))
                     targets)
               (push (union-input-expression ltarget slot type typmod) left-input)
               (push (union-input-expression rtarget slot type typmod) right-input)))
    (values (nreverse targets) (list (nreverse left-input) (nreverse right-input)))))

(defun analyze-union-order (order targets)
  (mapcar
   (lambda (item)
     (multiple-value-bind (position selected-p) (selected-order-target-position item targets)
       (unless selected-p
         (let ((raw (getf item :expr)))
           (when (eq (first raw) :column)
             (if (third raw)
                 (ereport "42P01" "missing FROM-clause entry for table ~a" (second raw))
                 (ereport "42703" "column ~a does not exist" (second raw))))
           (ereport "0A000" "only result column names can be used in UNION ORDER BY")))
       (when (member (getf (nth position targets) :type) '(:json :json-array))
         (json-equality-or-order-error (getf (nth position targets) :type) t))
       (cons (getf (nth position targets) :expr) (analyzed-order-direction item))))
   order))

(defun selected-expression-equal-p (left right)
  ;; SQL99 target matching compares meaning, independent of transition slots.
  (cond ((equal left right) t)
        ((and (sql-jsonb-p left) (sql-jsonb-p right))
         (string= (sql-jsonb-output left) (sql-jsonb-output right)))
        ((and (sql-decimal-p left) (sql-decimal-p right))
         (and (= (sql-decimal-coefficient left) (sql-decimal-coefficient right))
              (= (sql-decimal-scale left) (sql-decimal-scale right))))
        ((and (sql-expression-key-p left) (sql-expression-key-p right))
         (equal (sql-expression-key-value left) (sql-expression-key-value right)))
        ((and (consp left) (consp right)
              (member (first left) '(:col :window-ref))
              (member (first right) '(:col :window-ref))
              (getf (cddr left) :window-key) (getf (cddr right) :window-key))
         (equal (sql-expression-key-value (getf (cddr left) :window-key))
                (sql-expression-key-value (getf (cddr right) :window-key))))
        ((and (consp left) (consp right)
              (eq (first left) :col) (eq (first right) :col)
              (getf (cddr left) :aggregate-key) (getf (cddr right) :aggregate-key))
         (equal (sql-expression-key-value (getf (cddr left) :aggregate-key))
                (sql-expression-key-value (getf (cddr right) :aggregate-key))))
        ((and (subquery-expression-p left) (subquery-expression-p right))
         (and (eq (expr-type left) (expr-type right))
              (eql (expr-typmod left) (expr-typmod right))
              (equal (subquery-semantic-key (second left))
                     (subquery-semantic-key (second right)))))
        ((and (consp left) (consp right))
         (or (same-group-column-p left right)
             (and (selected-expression-equal-p (car left) (car right))
                  (selected-expression-equal-p (cdr left) (cdr right)))))
        (t nil)))

(defun selected-target-equal-p (left right)
  "Keep semantic aggregate identity separate from internal output slot numbers."
  (selected-expression-equal-p
   (getf left :source-expr (getf left :expr))
   (getf right :source-expr (getf right :expr))))

(defun distinct-order-target-position (item scope targets aggregate-p group-keys &optional descriptors)
  "Require a selected output as C transformDistinctClause does."
  (multiple-value-bind (position selected-p) (selected-order-target-position item targets)
    (when selected-p (return-from distinct-order-target-position position)))
  (let* ((*select-set-functions-allowed-p* t)
         (resolved (if aggregate-p
                       (caar (analyze-aggregate-order (list item) scope targets group-keys descriptors t))
                       (analyze-order-expression (getf item :expr) scope targets)))
         (position (position resolved targets :key (lambda (target) (getf target :expr))
                                              :test #'selected-expression-equal-p)))
    (unless position
      (ereport "42P10" "for SELECT DISTINCT, ORDER BY expressions must appear in select list"))
    position))

(defun projected-target-ref (target position)
  "Reference one projected output slot with the target's SQL type metadata."
  (list :col position :type (getf target :type) :typmod (getf target :typmod)))

(defun analyze-distinct-order (order scope targets aggregate-p group-keys &optional descriptors)
  "Order distinct rows using projected slots, without reevaluating targets."
  (loop for item in order
        for position = (distinct-order-target-position item scope targets aggregate-p group-keys descriptors)
        for target = (nth position targets)
        collect (cons (projected-target-ref target (1+ position))
                      (analyzed-order-direction item))))

;;; ---- evaluation ----
