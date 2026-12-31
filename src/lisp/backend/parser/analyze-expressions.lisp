;;;; Resolve casts, COALESCE, Boolean operators and CASE expressions.

(in-package #:pg)

(defun analyze-named-row-cast (raw target scope)
  "Coerce a RowExpr positionally against the current live columns, as in coerce_record_to_complex."
  (let* ((oid (resolve-named-row-type target))
         (fields (named-row-fields oid)))
    (when *view-literal-bindings*
      ;; Replace only the type syntax so the row's arguments still acquire their own bindings.
      (setf (gethash target *view-literal-bindings*)
            (list :named-row (second target) (third target) oid)))
    (when (and (eq (first raw) :const) (eq (second raw) +null+))
      (return-from analyze-named-row-cast
        (list :const +null+ :explicit-cast t :type :record :typmod -1 :fields fields :row-type-oid oid)))
    (unless (eq (first raw) :row-constructor)
      (let ((expression (analyze-expr raw scope)))
        (if (eql oid (expression-named-row-type-oid expression))
            (return-from analyze-named-row-cast expression)
            (ereport "42846" "cannot cast type ~a to ~a"
                     (sql-type-display-name (expr-type expression)) (sql-named-row-type-output oid)))))
    (unless (= (length (second raw)) (length fields))
      (ereport "42846" "cannot cast type record to ~a" (sql-named-row-type-output oid)))
    (list :row-constructor
          (loop for element in (second raw)
                for (nil type typmod) in fields
                collect (analyze-expr (list :cast element type typmod) scope))
          :type :record :typmod -1 :fields fields :row-type-oid oid)))

(defun analyze-cast-expression (expression scope)
  (let ((raw (second expression))
        (target (third expression))
        (typmod (fourth expression)))
    (when (named-row-syntax-p target)
      (return-from analyze-cast-expression (analyze-named-row-cast raw target scope)))
    (infer-query-parameter-type raw target)
    ;; Untyped strings and NULL have a known source type. They do not need
    ;; an intermediate analyzed constant before the cast can be folded.
    (when (and (eq (first raw) :const)
               (or (stringp (second raw)) (eq (second raw) +null+)))
      (sql-expression-type-description target)
      (let ((constant
              (list :const (cast-sql-text-literal (second raw) target typmod)
                    :explicit-cast t :type target :typmod typmod)))
        (return-from analyze-cast-expression
          (bind-persistent-constant expression constant))))
    (let* ((int2vector-literal (and (eq target :int2vector) (eq (first raw) :array-literal)))
           (argument
             (cond ((and (eq (first raw) :collate)
                         *query-parameter-types*
                         (untyped-query-parameter-p (query-parameter-under-collation raw)))
                    (resolve-deferred-query-parameter raw target scope))
                   ((and (or (sql-array-element-type target) int2vector-literal)
                         (eq (first raw) :array-literal))
                    (analyze-array-literal raw scope (if int2vector-literal :int2
                                                         (sql-array-element-type target))))
                   (t (analyze-expr raw scope))))
           (source (expr-type argument)))
      (sql-expression-type-description target)
      (unless (or int2vector-literal (sql-cast-allowed-p source target))
        (ereport "42846" "cannot cast type ~a to ~a" source target))
      (if (and (eq source target)
               ;; A procedural CALL destination survives only a cast that leaves its type and typmod intact.
               (if (plpgsql-call-destination argument)
                   (= typmod (expr-typmod argument))
                   (and (= typmod -1) (not (eq target :bit)))))
          (progn
            (when (and (eq (first argument) :const) (member target '(:int2 :int4 :int8)))
              (sql-cast-value (second argument) source target typmod))
            argument)
          (inherit-expression-collation
           (list :cast argument :type target :typmod typmod) (list argument))))))

(defun analyze-coalesce-expression (expression scope)
  "Match transformCoalesceExpr: resolve and coerce every argument before execution."
  (let* ((inputs (second expression))
         (arguments (mapcar (lambda (input) (analyze-common-type-input input scope t)) inputs)))
    (multiple-value-bind (coerced type)
        (coerce-common-type-inputs inputs arguments scope "COALESCE")
      (when (analyzed-expression-contains-set-p arguments)
        (ereport "0A000" "set-returning functions are not allowed in COALESCE"))
      (inherit-expression-collation
       (list :coalesce coerced :type type :typmod (common-expression-typmod coerced))
       coerced))))

(defun coerce-boolean-expression (expression construct)
  "Match coerce_to_boolean for supported Boolean input types and set checks."
  (let ((coerced (coerce-in-constant expression :bool)))
    (unless (eq (expr-type coerced) :bool)
      (ereport "42804" "argument of ~a must be type boolean, not type ~a"
               construct (typed-arg-name coerced)))
    (when (analyzed-expression-contains-set-p coerced)
      (ereport "42804" "argument of ~a must not return a set" construct))
    coerced))

(defun analyze-boolean-operand (raw scope construct)
  "Analyze an operand whose SQL construct requires boolean."
  (coerce-boolean-expression
   (or (analyze-common-type-input raw scope t)
       (resolve-deferred-query-parameter raw :bool scope))
   construct))

(defun analyze-boolean-expression (expression scope)
  "Analyze all Boolean operands before the executor may skip any of them."
  (let* ((kind (first expression))
         (construct (symbol-name kind))
         (operands (if (eq kind :not) (list (second expression))
                       (list (second expression) (third expression)))))
    (append (list kind)
            (mapcar (lambda (operand)
                      (analyze-boolean-operand operand scope construct))
                    operands)
            (list :type :bool :typmod -1))))

(defun analyze-case-expression (expression scope &optional comparison-input)
  (let* ((raw-branches (second expression))
         (fallback (third expression))
         (branches
           (mapcar
            (lambda (branch)
              (let* ((raw (first branch))
                     (condition
                       (if comparison-input
                           (let ((operand (or (analyze-common-type-input raw scope t)
                                              (resolve-deferred-query-parameter
                                               raw (or (comparison-parameter-type comparison-input)
                                                       (expr-type comparison-input)) scope))))
                             (make-collation-aware-comparison
                              "=" (analyze-comparison-operands comparison-input operand "=" t)
                              comparison-input operand))
                           (analyze-boolean-operand raw scope "CASE/WHEN")))
                     (value (analyze-common-type-input (second branch) scope t)))
                (unless (eq (expr-type condition) :bool)
                  (ereport "42804" "CASE condition must be boolean"))
                (list condition value)))
            raw-branches))
         (otherwise (analyze-common-type-input fallback scope t)))
    (multiple-value-bind (coerced type)
        (coerce-common-type-inputs (cons fallback (mapcar #'second raw-branches))
                                   (cons otherwise (mapcar #'second branches))
                                   scope "CASE")
      (when (analyzed-expression-contains-set-p (list branches otherwise))
        (ereport "0A000" "set-returning functions are not allowed in CASE"))
      (inherit-expression-collation
       (list :case
             (loop for branch in branches for value in (rest coerced)
                   collect (list (first branch) value))
             (first coerced) :type type :typmod (common-expression-typmod coerced))
       coerced))))

(defun analyze-simple-case-expression (expression scope)
  "Analyze comparisons against a placeholder for the single evaluated CASE input."
  (let* ((raw (fourth expression))
         (input (coerce-in-constant
                 (or (analyze-common-type-input raw scope t)
                     (resolve-deferred-query-parameter raw :text scope))
                 :text))
         (test (annotate-expression-collation
                (list :case-test :type (expr-type input) :typmod (expr-typmod input))
                (expr-collation input) nil))
         (searched (analyze-case-expression expression scope test)))
    (when (analyzed-expression-contains-set-p input)
      (ereport "0A000" "set-returning functions are not allowed in CASE"))
    (inherit-expression-collation
     (list :simple-case input searched :type (expr-type searched) :typmod (expr-typmod searched))
     (list searched))))
