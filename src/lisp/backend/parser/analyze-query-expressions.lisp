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

(defstruct plpgsql-variable name type typmod value argument-slot constant-p qualifier positional-name collation-oid row-type-oid)

(defvar *plpgsql-execution-p* nil)

(defvar *plpgsql-variables* nil)

(defparameter +plpgsql-positional-names+
  (coerce (loop for position from 1 to 100 collect (format nil "$~d" position))
          'simple-vector)
  "Reusable names through C PostgreSQL's default FUNC_MAX_ARGS.")

(defun plpgsql-positional-name (position)
  "Reuse ordinary argument names across invocations and parameter analysis.
Other positions still get their canonical spelling for diagnostics and lookup."
  (if (<= 1 position (length +plpgsql-positional-names+))
      (svref +plpgsql-positional-names+ (1- position))
      (format nil "$~d" position)))

(defvar *sql-routine-input-collation* nil
  "The caller's resolved collation while analyzing a stored routine body.")

(defun note-plpgsql-call-destination (expression variable)
  (when *plpgsql-call-destinations*
    (setf (gethash expression *plpgsql-call-destinations*) variable))
  expression)

(defun plpgsql-variable-expression (variable)
  (let ((expression (list :const (plpgsql-variable-value variable) :explicit-cast t
                          :type (plpgsql-variable-type variable)
                          :typmod (plpgsql-variable-typmod variable))))
    (let ((oid (or (plpgsql-variable-collation-oid variable) *sql-routine-input-collation*)))
      (when oid (annotate-expression-collation expression oid nil)))
    (note-plpgsql-call-destination expression variable)))

(defun find-plpgsql-variable (name &optional qualifier)
  "Return the nearest matching procedural binding.
Scan unqualified names directly to avoid sequence dispatch during parameter rebinding."
  (if (or qualifier (and (plusp (length name)) (char= #\$ (char name 0))))
      (find-if (lambda (binding)
                 (and (or (null qualifier)
                          (equal qualifier (plpgsql-variable-qualifier binding)))
                      (or (equal name (plpgsql-variable-name binding))
                          (equal name (plpgsql-variable-positional-name binding)))))
               *plpgsql-variables*)
      (loop for binding in *plpgsql-variables*
            when (equal name (plpgsql-variable-name binding))
              return binding)))

(defun make-analyzed-query-parameter (position type)
  (let ((parameter (list :parameter position :type type :typmod -1)))
    (when (and *sql-routine-parse-context* *sql-routine-input-collation*)
      (annotate-expression-collation parameter *sql-routine-input-collation* nil))
    parameter))

(defun analyze-routine-column-fallback (expr table)
  (let* ((routine *sql-routine-parse-context*)
         (qualifier (and (third expr) (second expr)))
         (name (or (third expr) (second expr)))
         (slot (and routine (or (null qualifier) (equal qualifier (pg-routine-name routine)))
                    (position name (pg-routine-argument-names routine) :test #'equal)))
         (variable (when *plpgsql-execution-p*
                     (find-plpgsql-variable name qualifier)))
         (fallback
           (cond (variable (plpgsql-variable-expression variable))
                 (slot (make-analyzed-query-parameter
                        (1+ slot) (nth slot (pg-routine-argument-types routine)))))))
    (flet ((use-fallback ()
             (when (and slot (not variable)
                        (eq *persistent-expression-context* :sql-routine-body)
                        *view-literal-bindings*)
               (setf (gethash expr *view-literal-bindings*) (list :parameter (1+ slot) :routine-argument-name name)))
             fallback))
      (cond
        ;; Without a SQL source, the routine binding can be returned directly.
        ((and fallback (null table)) (use-fallback))
        (fallback
         (handler-case
             (let ((resolved (analyze-column-expression expr table)))
               (when *plpgsql-execution-p*
                 (ereport "42702" "column reference \"~a\" is ambiguous" name))
               resolved)
           (pg-error (condition)
             (unless (member (pg-error-sqlstate condition) '("42703" "42P01") :test #'equal)
               (error condition))
             (use-fallback))))
        (t (analyze-column-expression expr table))))))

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
         (annotate-expression-collation
          (list :col (pg-column-attnum col)
                :type (pg-column-type col)
                :typmod (pg-column-typmod col)
                :notnull (pg-column-notnull col)
                :table-oid (pg-class-oid table)
                :attnum (pg-column-attnum col))
          (pg-column-collation-oid col) nil))))))

(defun report-unresolved-query-parameter (index)
  (ereport "42P18" "could not determine data type of parameter $~a" index))

(declaim (inline analyze-column-in-context))

(defun analyze-column-in-context (expr table)
  (if (or *sql-routine-parse-context* *plpgsql-execution-p*)
      (analyze-routine-column-fallback expr table)
      (analyze-column-expression expr table)))

(defvar *unresolved-query-parameter-occurrences* :disabled
  "Parse-local parameter occurrences that received no type from their own context.")

(defun analyze-type-neutral-expression (input scope &optional previously-untyped-p)
  "Retain an unknown occurrence until extended Parse finishes analysis."
  (let ((parameter (if (eq (first input) :collate)
                       (query-parameter-under-collation input)
                       input)))
    (if (and (not (eq *unresolved-query-parameter-occurrences* :disabled))
             (or previously-untyped-p (untyped-query-parameter-p parameter)))
        (let ((occurrence (list :parameter (second parameter) :type :unknown :typmod -1))
              (collation (resolve-deferred-parameter-collation input)))
          (when collation
            (nconc occurrence (list :collation-oid collation :explicit-collation-p t)))
          (push occurrence *unresolved-query-parameter-occurrences*)
          occurrence)
        (analyze-expr input scope))))

(defun validate-query-parameter-occurrences ()
  "Reject unknown occurrences if a different occurrence established their slot's type."
  (dolist (occurrence (reverse *unresolved-query-parameter-occurrences*))
    (let ((number (second occurrence)))
      (when (and (eq (expr-type occurrence) :unknown)
                 (query-parameter-slot number *query-parameter-types*))
        (ereport "42P08" "could not determine data type of parameter $~d" number)))))

(defun analyze-explicit-collation (expression scope)
  "Validate and mark a COLLATE clause on an analyzed expression."
  (when (and *prepared-coercions*
             (not *record-prepared-coercions-p*)
             (gethash expression *prepared-coercions*))
    ;; Parse coerced an unknown parameter to a noncollatable type.
    (return-from analyze-explicit-collation
      (analyze-expr (query-parameter-under-collation expression) scope)))
  (let* ((operand (analyze-expr (second expression) scope))
         (type (expr-type operand)))
    (unless (plusp (sql-type-collation-oid type))
      (ereport "42804" "collations are not supported by type ~a" (sql-type-display-name type)))
    (let* ((oid (resolve-sql-collation (or (third expression) "default") (fourth expression)))
           (copy (copy-list operand))
           (collation (member :collation-oid copy)))
      (if collation
          (setf (second collation) oid
                (second (member :explicit-collation-p copy)) t)
          (annotate-expression-collation copy oid t))
      ;; Explicit strength also propagates to parents. Keep the clause at
      ;; its syntactic site for serialization.
      (unless (member :collate-clause-p copy)
        (nconc copy (list :collate-clause-p t)))
      copy)))

(defun analyze-unary-expression (expr table)
  (let* ((operator (second expr))
         (operand (third expr))
         (e (progn
              (when (and *query-parameter-types* (untyped-query-parameter-p operand))
                (cond ((member operator '("+" "@" "|/" "||/") :test #'string=)
                       (infer-query-parameter-type operand :float8))
                      ((member operator '("-" "~") :test #'string=)
                       (report-operator-resolution-error
                        operator (list (list :const +null+ :type :text)) t))))
              (analyze-expr operand table))))
    (when (string= operator "+")
      (unless (or (in-unknown-constant-p e)
                  (sql-catalog-prefix-operator operator (expr-type e)))
        (report-operator-resolution-error operator (list e)))
      (let ((operand (if (in-unknown-constant-p e) (coerce-common-expression e :float8) e)))
        (return-from analyze-unary-expression
          (list :unary operator operand :type (expr-type operand) :typmod -1))))
    (when (member operator '("@" "|/" "||/") :test #'string=)
      ;; parse_oper.c's left_oper selects a pg_operator candidate before coercion;
      ;; operand analysis comes first, and input conversion precedes execution.
      (unless (or (in-unknown-constant-p e)
                  (member (expr-type e) '(:int2 :int4 :int8 :numeric :float4 :float8)))
        (report-operator-resolution-error (second expr) (list e)))
      ;; Share function coercion while retaining operator identity for grouping.
      (let ((operand (if (string= (second expr) "@")
                         (first (third (analyze-basic-numeric-function "abs" (list e))))
                         (coerce-common-expression e :float8))))
        (return-from analyze-unary-expression
          (list :unary (second expr) operand :type (expr-type operand) :typmod -1))))
    (when (string= (second expr) "~")
      (when (in-unknown-constant-p e)
        (report-operator-resolution-error "~" (list e) t))
      (when (eq (expr-type e) :varbit)
        (setf e (coerce-common-expression e :bit)))
      (unless (sql-catalog-prefix-operator operator (expr-type e))
        (report-operator-resolution-error (second expr) (list e)))
      (return-from analyze-unary-expression
        (list :unary "~" e :type (expr-type e) :typmod -1)))
    (unless (string= (second expr) "-")
      (ereport "42883" "operator does not exist: ~a ~a" (second expr) (typed-arg-name e)))
    (when (in-unknown-constant-p e)
      (report-operator-resolution-error "-" (list e) t))
    (unless (sql-catalog-prefix-operator operator (expr-type e))
      (report-operator-resolution-error "-" (list e)))
    (list :unary operator e :type (expr-type e) :typmod -1)))

(defun reject-scalar-call-aggregate-decorations (expr)
  "Report aggregate-only syntax after resolving a scalar call."
  (let* ((options (cdddr expr))
         (decoration (cond ((getf options :call-distinct) "DISTINCT")
                           ((getf options :call-order) "ORDER BY")
                           ((getf options :call-filter) "FILTER")
                           ((getf options :call-star) "(*)"))))
    (when decoration
      (let* ((schema (getf options :schema))
             (name (second expr))
             (call-name (if schema (format nil "~a.~a" schema name) name)))
        (ereport "42809" "~a specified, but ~a is not an aggregate function"
                 (if (getf options :call-star) (format nil "~a(*)" call-name) decoration)
                 call-name)))
    (when (getf options :null-treatment)
      (let ((schema (getf options :schema))
            (name (second expr)))
        (ereport "42809" "RESPECT/IGNORE NULLS specified, but ~a is not a window function"
                 (if schema (format nil "~a.~a" schema name) name))))))

(defun check-function-call-arity (call scope)
  "Reject oversized calls after analyzing inputs and FILTER, as ParseFuncOrColumn does."
  (when (and (nthcdr +max-routine-input-arguments+ (third call))
             (not (getf (cdddr call) :minmax-syntax-p)))
    (dolist (argument (third call))
      (let ((input (if (eq (first argument) :named-arg) (third argument) argument)))
        (unless (untyped-query-parameter-occurrence-p input)
          (analyze-expr input scope))))
    (analyze-aggregate-filter call scope)
    (ereport "54023" "cannot pass more than ~d arguments to a function"
             +max-routine-input-arguments+)))

(defparameter +hypothetical-aggregate-kinds+
  '(("rank" . :hypothetical-rank)
    ("dense_rank" . :hypothetical-dense-rank)
    ("percent_rank" . :hypothetical-percent-rank)
    ("cume_dist" . :hypothetical-cume-dist))
  "Keep hypothetical transitions distinct from the same-named window routines.")

(defun hypothetical-aggregate-kind-p (kind)
  (rassoc kind +hypothetical-aggregate-kinds+))

(defun hypothetical-aggregate-kind-for-name (name)
  (cdr (assoc name +hypothetical-aggregate-kinds+ :test #'equal)))

(defun validate-ordered-set-inputs (call descriptor arguments qualified-name)
  "Check the direct-argument split after callable ranking has selected a signature."
  (let* ((direct-count (length (third call)))
         (sort-arguments (nthcdr direct-count arguments))
         (sort-count (length sort-arguments))
         (hypothetical-p (equal (scalar-builtin-argument-types descriptor) '(:variadic-any)))
         (expected (if hypothetical-p sort-count (if (string= (scalar-builtin-name descriptor) "mode") 0 1))))
    (unless (= direct-count expected)
      (ereport "42883" "function ~a(~a) does not exist"
               qualified-name (call-signature arguments)
               :hint (if hypothetical-p
                         (format nil "To use the hypothetical-set aggregate ~a, the number of hypothetical direct arguments (here ~d) must match the number of ordering columns (here ~d)."
                                 qualified-name direct-count sort-count)
                         (format nil "There is an ordered-set aggregate ~a, but it requires ~d direct argument~:p, not ~d."
                                 qualified-name expected direct-count))))
    (when (getf (cdddr call) :null-treatment)
      (ereport "42809" "aggregate functions do not accept RESPECT/IGNORE NULLS"))))

(defun resolve-within-group-call (call inputs arguments schema over-p)
  "Select the callable before checking whether it requires or accepts WITHIN GROUP."
  (let* ((name (second call))
         (qualified-name (if schema (format nil "~a.~a" schema name) name))
         (arity (length inputs))
         (within-group-p (getf (cdddr call) :call-within-group))
         (saved (native-aggregate-window-binding call))
         (bound-p (and (consp saved) (eq (first saved) :native-aggregate-window)))
         (aggregates
           (if bound-p
               (list (sql-native-procedure-by-oid (second saved)))
               (if (native-call-namespace-overrides-p)
                   (native-aggregate-window-catalog-candidates name)
                   (let ((hypothetical
                           (when (assoc name +hypothetical-aggregate-kinds+ :test #'equal)
                             (find-native-aggregate-window-descriptor name '(:variadic-any)))))
                     (if hypothetical
                         (adjoin hypothetical (aggregate-call-candidates name arity))
                         (aggregate-call-candidates name arity))))))
         (stored (unless bound-p (stored-routine-candidates name schema arity)))
         (candidates
           (if bound-p aggregates
               (visible-native-call-family name aggregates)))
         (signatures (positional-native-overload-signatures (remove nil candidates) arity)))
    (when (and schema (not (sql-namespace-oid schema)))
      (ereport "3F000" "schema ~s does not exist" schema))
    (multiple-value-bind (stored native)
        (if bound-p
            (values nil (mapcar #'car signatures))
            (visible-positional-routine-overloads stored (mapcar #'car signatures) arity schema))
      (let* ((ranked (rank-positional-callable-candidates inputs arguments stored native t))
             (selected (select-ranked-callable qualified-name ranked arguments))
             (descriptor (cdr (assoc selected signatures)))
             (implementation (when descriptor (scalar-builtin-name descriptor)))
             (hypothetical-kind
               (when (and descriptor
                          (equal (scalar-builtin-argument-types descriptor) '(:variadic-any)))
                 (cdr (assoc implementation +hypothetical-aggregate-kinds+ :test #'equal)))))
        (when (pg-routine-p selected)
          (check-stored-routine-call-kind selected nil qualified-name arguments nil))
        (cond
          ((and (member descriptor aggregates)
                (or hypothetical-kind
                    (member implementation '("mode" "percentile_disc" "percentile_cont") :test #'equal)))
           (unless within-group-p
             (ereport "42809" "WITHIN GROUP is required for ordered-set aggregate ~a" qualified-name))
           (when over-p
             (ereport "0A000" "OVER is not supported for ordered-set aggregate ~a" qualified-name))
           (validate-ordered-set-inputs call descriptor arguments qualified-name)
           (cond ((equal implementation "mode") :mode)
                 (hypothetical-kind hypothetical-kind)
                 (t
                  (let ((types (scalar-builtin-argument-types descriptor)))
                    (if (equal implementation "percentile_disc")
                        (values :percentile-disc nil (first types))
                        (values :percentile-cont (second types) (first types)))))))
          ((not within-group-p) nil)
          ((and descriptor (member descriptor aggregates))
           (if (eql #\w (native-implementation-prokind descriptor))
               (if over-p
                   (ereport "42809" "window function ~a cannot have WITHIN GROUP" qualified-name)
                   (ereport "42809" "window function ~a requires an OVER clause" qualified-name))
               (ereport "42809" "~a is not an ordered-set aggregate, so it cannot have WITHIN GROUP"
                        qualified-name)))
          (t
           (ereport "42809" "WITHIN GROUP specified, but ~a is not an aggregate function"
                    qualified-name)))))))

(defun analyze-within-group-inputs (call scope &optional over-p)
  "Analyze direct arguments, sort operands and FILTER in routine lookup order."
  (let* ((order (getf (cdddr call) :call-within-group))
         (inputs (append (third call) (mapcar (lambda (item) (getf item :expr)) order)))
         (lookup-call (list* :func (second call) inputs (cdddr call)))
         (filter nil))
    (check-function-call-arity lookup-call scope)
    (multiple-value-bind (arguments names unresolved)
        (analyze-catalog-call-inputs inputs scope :defer-untyped-p t
                                                  :before-named-validation
                                                  (lambda () (setf filter (analyze-aggregate-filter call scope))))
      (declare (ignore names))
      (multiple-value-bind (kind sort-type fraction-type)
          (resolve-within-group-call call inputs arguments (getf (cdddr call) :schema) over-p)
        (flet ((coerce-argument (position type)
                 (if (nth position unresolved)
                     (resolve-deferred-query-parameter (nth position inputs) type scope)
                     (coerce-scalar-builtin-argument (nth position arguments) type))))
          (if (hypothetical-aggregate-kind-p kind)
              (let ((width (length (third call))) (direct-args nil) (sort-args nil))
                (loop for index below width
                      for direct in arguments
                      for sort in (nthcdr width arguments)
                      for type = (common-expression-type (list sort direct) "WITHIN GROUP")
                      do (push (coerce-argument index type) direct-args)
                         (push (coerce-argument (+ width index) type) sort-args))
                (analyze-aggregate-call call scope (nreverse sort-args) nil filter kind
                                        (nreverse direct-args)))
              (let* ((input (if sort-type (coerce-argument 1 sort-type) (car (last arguments))))
                     (direct-args (when fraction-type (list (coerce-argument 0 fraction-type)))))
                (when (in-unknown-constant-p input)
                  (ereport "42804" "could not determine polymorphic type because input has type unknown"))
                (analyze-aggregate-call call scope (list input) nil filter kind direct-args))))))))

(defun catalog-aggregate-overload-candidates (expr)
  "Return catalog aggregate candidates when a rename can change call classification."
  (let* ((binding (native-aggregate-window-binding expr))
         (name (second expr)))
    (cond
      ((and (consp binding) (eq (first binding) :native-aggregate-window))
       (let ((native (sql-native-procedure-by-oid (second binding))))
         (when (and native (not (equal name (scalar-builtin-name native))))
           (list native))))
      ((and (null binding) (native-call-namespace-overrides-p))
       (let ((aggregates (native-aggregate-window-catalog-candidates name)))
         (when (and aggregates
                    (some (lambda (entry) (not (equal name (first entry))))
                          (visible-native-procedure-entries name)))
           aggregates))))))

(defun rank-renamed-aggregate-overloads (expr scope aggregates)
  "Rank a renamed aggregate or a competing callable while analyzing operands once."
  (let* ((name (second expr))
         (raw (third expr))
         (options (cdddr expr))
         (schema (getf options :schema))
         (binding (native-aggregate-window-binding expr))
         (stored (unless binding (stored-routine-candidates name schema (length raw))))
         (native (if binding aggregates
                     (visible-native-call-candidates
                      (visible-native-call-family name aggregates)
                      schema)))
         (filter nil)
         (before-lookup
           (when (or schema (getf options :call-filter))
             (lambda ()
               (when (getf options :call-filter)
                 (setf filter (analyze-aggregate-filter expr scope)))
               (when (and schema (not (sql-namespace-oid schema)))
                 (ereport "3F000" "schema ~s does not exist" schema))))))
    (if (find :named-arg raw :key #'first)
        (multiple-value-bind (result arguments descriptor argument-order)
            (rank-mixed-named-routines name raw scope stored native options
                                       :aggregate-p t :before-lookup before-lookup)
          (values result descriptor arguments nil filter argument-order))
        (let ((signatures (positional-native-overload-signatures
                           native (length raw) (getf options :variadic))))
          (multiple-value-bind (stored-visible native-visible)
              (if binding (values nil (mapcar #'car signatures))
                  (visible-positional-routine-overloads
                   stored (mapcar #'car signatures) (length raw) schema (getf options :variadic)))
            (multiple-value-bind (result arguments ranked unresolved)
                (rank-mixed-positional-routines name raw scope stored-visible native-visible
                                                options t before-lookup t)
              (when result
                (return-from rank-renamed-aggregate-overloads (values result nil nil nil filter)))
              (let* ((qualified (if schema (format nil "~a.~a" schema name) name))
                     (effective (select-ranked-callable qualified ranked arguments)))
                (values nil (cdr (assoc effective signatures)) arguments unresolved filter nil))))))))

(defun selected-window-call-kind (descriptor call)
  "Validate a resolved callable's OVER clause and return its execution kind."
  (let ((implementation (scalar-builtin-name descriptor)))
    (case (native-implementation-prokind descriptor)
      (#\a
       (values (or (aggregate-call-kind-for-name implementation (third call) nil)
                   (ereport "42809" "WITHIN GROUP is required for ordered-set aggregate ~@[~a.~]~a"
                            (getf (cdddr call) :schema) (second call)))
               t))
      (#\w (ranking-window-kind-for-name implementation))
      (otherwise (reject-scalar-over-call call)))))

(defun analyze-renamed-aggregate-overload (expr scope candidates)
  "Dispatch a renamed callable using its selected canonical catalog identity."
  (multiple-value-bind (stored descriptor arguments unresolved filter)
      (rank-renamed-aggregate-overloads expr scope candidates)
    (when stored
      (let* ((options (cdddr stored))
             (oid (getf options :routine-oid))
             (routine (when oid (sql-stored-routine-by-oid oid))))
        (when routine
          (record-view-call-site-binding expr (cons oid (getf options :routine-signature)))
          (record-prepared-routine-selection expr routine)))
      (return-from analyze-renamed-aggregate-overload stored))
    (let ((name (second expr))
          (schema (getf (cdddr expr) :schema)))
      (case (native-implementation-prokind descriptor)
        (#\a
         (unless (aggregate-call-kind-for-name (scalar-builtin-name descriptor) (third expr) nil)
           (ereport "42809" "WITHIN GROUP is required for ordered-set aggregate ~@[~a.~]~a" schema name))
         (analyze-aggregate-call expr scope arguments unresolved filter nil nil descriptor))
        (#\w
         (ereport "42809" "window function ~@[~a.~]~a requires an OVER clause" schema name))
        (otherwise
         (reject-scalar-call-aggregate-decorations expr)
         (let* ((types (positional-routine-parameter-types descriptor arguments (getf (cdddr expr) :variadic)))
                (resolved (if (some #'identity unresolved)
                              (loop for input in (third expr) for argument in arguments
                                    for pending in unresolved for type in types
                                    collect (if pending (resolve-deferred-query-parameter input type scope)
                                                argument))
                              arguments))
                (result (analyze-selected-native-call expr scope schema (list descriptor) resolved t))
                (binding (analyzed-native-call-binding expr result (cdddr result))))
           (record-view-call-site-binding expr binding)
           (record-prepared-routine-selection expr binding)
           result))))))

(defun analyze-function-call-expression (expr table)
  (when (getf (cdddr expr) :merge-action-syntax)
    (unless *merge-returning-action-slot*
      (ereport "42601" "MERGE_ACTION() can only be used in the RETURNING list of a MERGE command"))
    (return-from analyze-function-call-expression
      (select-outer-reference
       (list :col (cdr *merge-returning-action-slot*) :type :text :typmod -1 :attnum 0)
       (- *select-cte-level* (car *merge-returning-action-slot*)))))
  (when (getf (cdddr expr) :call-within-group)
    (return-from analyze-function-call-expression (analyze-within-group-inputs expr table)))
  (check-function-call-arity expr table)
  (let ((candidates (catalog-aggregate-overload-candidates expr)))
    (when candidates
      (return-from analyze-function-call-expression
        (analyze-renamed-aggregate-overload expr table candidates))))
  (if (raw-aggregate-kind expr)
      (multiple-value-bind (stored arguments unresolved argument-order filter)
          (analyze-competing-stored-aggregate-name expr table)
        (declare (ignore argument-order))
        (or (when stored
              (analyze-aggregate-filter expr table)
              (reject-scalar-call-aggregate-decorations expr)
              stored)
            (analyze-aggregate-call expr table arguments unresolved filter)))
      (let* ((lookup-arguments
               (let* ((inputs (third expr))
                      (options (cdddr expr))
                      (ordered-set-name-p
                        (and (or (member (second expr) '("mode" "percentile_disc" "percentile_cont") :test #'equal)
                                 (and inputs (assoc (second expr) +hypothetical-aggregate-kinds+ :test #'equal)))
                             (not (getf options :variadic))
                             (not (find :named-arg inputs :key #'first)))))
                 (when (or ordered-set-name-p (getf options :call-filter))
                   ;; Keep the argument types seen before FILTER can infer parameters.
                   (let ((arguments
                           (analyze-catalog-call-inputs
                            inputs table :defer-untyped-p t
                            :before-named-validation (lambda () (analyze-aggregate-filter expr table)))))
                     (when ordered-set-name-p
                       (resolve-within-group-call expr inputs arguments (getf options :schema) nil))
                     arguments))))
             (result (analyze-scalar-call-site expr table lookup-arguments)))
        (reject-scalar-call-aggregate-decorations expr)
        (when (and (member *persistent-expression-context* '(:routine-default :table-expression))
                   (equal (getf (cdddr expr) :schema) "pg_catalog")
                   (eq (first result) :func))
          (setf (getf (cdddr result) :qualified-native-call) t))
        result)))

(defun analyze-json-predicate (expression scope)
  (destructuring-bind (operator raw kind unique-keys-p) expression
    (let* ((input (or (analyze-common-type-input raw scope t)
                      (resolve-deferred-query-parameter raw :text scope)))
           (type (expr-type input)))
      (cond ((or (in-unknown-constant-p input) (eq :string (sql-type-category type)))
             (setf input (coerce-common-expression input :text)))
            ((not (member type '(:bytea :json :jsonb)))
             (ereport "42804" "cannot use type ~a in IS JSON predicate" (typed-arg-name input))))
      (list operator input kind unique-keys-p :type :bool :typmod -1))))

(defun analyze-expr (expr table)
  "Resolve column references and annotate expression types."
  (case (first expr)
    (:parameter
     (let ((type (query-parameter-slot (second expr) *query-parameter-types*)))
       (unless type (report-unresolved-query-parameter (second expr)))
       (make-analyzed-query-parameter (second expr) type)))
    (:plpgsql-parameter
     (let* ((position (second expr))
            (variable (find-plpgsql-variable (plpgsql-positional-name position)))
            (slot (and variable (plpgsql-variable-argument-slot variable))))
       (cond (slot (note-plpgsql-call-destination
                    (make-analyzed-query-parameter (1+ slot) (plpgsql-variable-type variable))
                    variable))
             (variable (plpgsql-variable-expression variable))
             (t (ereport "42P02" "there is no parameter $~a" position)))))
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
    (:nullif (analyze-nullif-expression expr table))
    ((:collate :default-collation) (analyze-explicit-collation expr table))
    (:case (analyze-case-expression expr table))
    (:simple-case (analyze-simple-case-expression expr table))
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
    (:row-constructor
     (let* ((fields (analyze-row-fields expr table))
            (descriptors
              (loop for field in fields for index from 1
                    collect (list (format nil "f~d" index)
                                  (if (in-unknown-constant-p field) :unknown (expr-type field))
                                  (expr-typmod field)))))
       (list :row-constructor fields :type :record :typmod -1 :fields descriptors)))
    (:whole-row (resolve-select-whole-row table (second expr)))
    (:binop (analyze-binop-expression expr table))
    (:unary (analyze-unary-expression expr table))
    ((:and :or :not) (analyze-boolean-expression expr table))
    (:in (analyze-in-expression expr table))
    (:is-null
     (list :is-null (analyze-type-neutral-expression (second expr) table) (third expr)
           :type :bool :typmod -1))
    (:is-bool
     (list :is-bool (analyze-boolean-operand (second expr) table "IS")
           (third expr)
           (fourth expr) :type :bool :typmod -1))
    (:is-json (analyze-json-predicate expr table))
    (:func (analyze-function-call-expression expr table))
    (:count-star
     (analyze-aggregate-call expr table))
    (t
     (ereport "XX000" "cannot analyze expression ~a" expr))))

(defun cast-target-default-name (ast)
  "A cast supplies a weak type label. Stronger inner labels take precedence."
  (let ((argument (second ast))
        (type (third ast)))
    (loop while (eq (first argument) :cast) do (setf argument (second argument)))
    (case (first argument)
      (:func (second argument))
      ((:column :count-star :coalesce :nullif :window :array-literal :row-constructor)
       (target-default-name argument))
      (t (cond ((named-row-syntax-p type) (second type))
               ((eq type :pg-lsn) "pg_lsn")
               (t (string-downcase (symbol-name (or (sql-array-element-type type) type)))))))))

(defun target-default-name (ast)
  (case (first ast)
    ((:window :array-subscript :array-slice) (target-default-name (second ast)))
    (:column
     (if (third ast) (third ast) (second ast)))
    (:array-literal "array")
    (:row-constructor "row")
    (:coalesce "coalesce")
    (:nullif "nullif")
    ((:collate :default-collation) (target-default-name (second ast)))
    ((:case :simple-case) "case")
    (:count-star "count")
    (:func (second ast))
    (:record-field (third ast))
    (:cast (cast-target-default-name ast))
    (:view-bound-constant (third ast))
    (t "?column?")))

(defun analyze-target (target table &optional preanalyzed)
  (let* ((ast (getf target :expr))
         (alias (getf target :alias))
         (resolved (or preanalyzed
                       (let ((*select-set-functions-allowed-p* t)) (analyze-expr ast table))))
         (direct-column (loop for expression = resolved then (third expression)
                              while (eq (first expression) :outer-ref)
                              finally (return (and (member (first expression) '(:col :tableoid)) expression))))
         (type (expr-type resolved))
         (typmod (expr-typmod resolved))
         (name (or alias (subquery-default-name resolved)
                   (target-default-name ast))))
    (list :expr resolved
          :name name
          :type type
          :typmod typmod
          :table-oid (or (and (eq type :record)
                              (getf (expression-named-row-metadata resolved) :table-oid))
                         (and direct-column (getf direct-column :table-oid))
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

(defun sql-composite-call-fields (raw scope)
  "Read the fields from the routine chosen for this composite expansion."
  (when (eq (first raw) :single-record)
    (setf raw (second raw)))
  (unless (eq (first raw) :func)
    (ereport "42809" "expression is not a supported composite type"))
  (let* ((*select-set-functions-allowed-p* t)
         (call (analyze-expr raw scope)))
    (or (when (and (member (first call) '(:func :set-func))
                   (eq (expr-type call) :record))
          (getf (cdddr call) :fields))
        (ereport "42809" "expression is not a supported composite type"))))

(defun qualified-star-targets (qualifier scope)
  (multiple-value-bind (relation depth) (resolve-select-qualified-relation scope qualifier)
    (loop for column in (select-relation-columns relation)
          for target = (select-column-target column)
          do (setf (getf target :expr) (select-outer-reference (getf target :expr) depth))
          collect target)))

(defun routine-call-record-fields (options)
  "Reuse the analyzed named descriptor without advertising it as a caller column list."
  (or (getf options :expected-record-fields)
      (and (getf options :row-type-oid) (getf options :fields))))

(defun analyze-from-function-target (target scope)
  "Analyze a top-level FROM call and attach any caller-supplied record descriptor."
  (let* ((analyzed (analyze-target (list :expr (second (getf target :expr))
                                         :alias (getf target :function-alias)) scope))
         (call (getf analyzed :expr))
         (properties (when (member (first call) '(:func :set-func)) (cdddr call)))
         (signature (getf properties :routine-signature))
         (stored-set-p (and (eq (first call) :set-func) signature))
         (declared-fields (getf properties :fields))
         (definitions (getf target :column-definitions)))
    (when (if (eq (first call) :set-func)
              (some #'analyzed-expression-contains-set-p (third call))
              (analyzed-expression-contains-set-p call))
      (ereport "0A000" "set-returning functions must appear at top level of FROM"))
    (when stored-set-p
      (setf (getf (cdddr call) :materialize-routine-set-p) t))
    (when definitions
      (cond ((not (eq (expr-type call) :record))
             (ereport "42601" "a column definition list is only allowed for functions returning \"record\""))
            ((getf properties :row-type-oid)
             (ereport "42601" "a column definition list is redundant for a function returning a named composite type"))
            (declared-fields
             (ereport "42601" "a column definition list is redundant for a function with OUT parameters"))
            ((null signature)
             (ereport "0A000" "caller-defined record results require a stored function")))
      (loop for (name) in definitions
            for tail on (cdr definitions)
            when (member name tail :key #'first :test #'equal)
              do (ereport "42701" "column name \"~a\" specified more than once" name))
      (setf (getf (cdddr call) :expected-record-fields) definitions))
    (if (eq (expr-type call) :record)
        (let ((fields (or definitions declared-fields))
              (record (if (eq (first call) :set-func) call (cons :single-record (cdr call)))))
          (unless fields
            (ereport "42601" "a column definition list is required for functions returning \"record\""))
          (loop for (name type modifier) in fields for position from 0
                for typmod = (or modifier -1)
                collect (list :expr (list :record-field record position :type type :typmod typmod)
                              :name (or name (format nil "column~d" (1+ position)))
                              :type type :typmod typmod :table-oid 0 :attnum 0)))
        (progn
          (when (and stored-set-p (caar declared-fields))
            (setf (getf analyzed :name) (caar declared-fields)))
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
           ;; Each field gets a fresh analyzed expression while the raw
           ;; call site retains its identity across Parse and Bind.
           (let ((call (second raw)))
             (loop for (name type) in (sql-composite-call-fields call scope)
                   collect (list :expr (list :record-field
                                             (if (getf (cddr raw) :once)
                                                 (list :single-record call)
                                                 call) name)
                                 :alias name))))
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
  ;; As in ParseFuncOrColumn, a fixed signature ignores the VARIADIC marker.
  (let* ((filtered
           (and (= 2 (length arguments))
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
         (fields (getf (if (eq (first record) :row-constructor) (cddr record) (cdddr record))
                       :fields))
         (position (position (third raw) fields :key #'first :test #'string=)))
    (unless (eq (expr-type record) :record)
      (ereport "42809" "expression is not a composite type"))
    (unless position (ereport "42703" "record has no field \"~a\"" (third raw)))
    ;; A selected whole-row field is an ordinary attribute reference.
    (if (eq (first record) :whole-row)
        (select-outer-reference (nth position (third record)) (if outer-p (second operand) 0))
        (let ((field (list :record-field operand position
                           :type (second (nth position fields)) :typmod -1)))
          (when (eq (first record) :row-constructor)
            ;; FieldSelect exposes the field's collation at implicit strength.
            (annotate-expression-collation
             field (expr-collation (nth position (second record))) nil))
          field))))

(defun analyze-expanded-target (target scope)
  "Keep already analyzed star columns, including merged JOIN USING expressions."
  (if (getf target :type) (copy-list target) (analyze-target target scope)))

(defun analyze-targets (targets table)
  (mapcar (lambda (target) (analyze-expanded-target target table))
          (expand-select-targets targets table)))

(defun legacy-native-call-identical-p (legacy bound signature)
  "Match an older stored expression only when its fallback would select SIGNATURE."
  (let* ((name (second legacy))
         (arguments (third legacy))
         (builtin (and (not (getf (cdddr legacy) :routine-signature))
                       (scalar-builtin-for-call name arguments (first arguments)))))
    (when (and builtin (equal signature (scalar-builtin-argument-types builtin)))
      (let ((without-signature (copy-list bound)))
        (remf (cdddr without-signature) :builtin-argument-types)
        (analyzed-expression-identical-p legacy without-signature)))))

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
         (when (and (eq (car left) :func) (eq (car right) :func)
                    (consp (cdr left)) (consp (cdr right))
                    (consp (cddr left)) (consp (cddr right))
                    (stringp (second left)) (equal (second left) (second right)))
           (let ((left-signature (getf (cdddr left) :builtin-argument-types :unbound))
                 (right-signature (getf (cdddr right) :builtin-argument-types :unbound)))
             (unless (equal left-signature right-signature)
               (return-from analyzed-expression-identical-p
                 (cond ((eq left-signature :unbound)
                        (legacy-native-call-identical-p left right right-signature))
                       ((eq right-signature :unbound)
                        (legacy-native-call-identical-p right left left-signature)))))))
         (and (analyzed-expression-identical-p (car left) (car right))
              (analyzed-expression-identical-p (cdr left) (cdr right))))
        (t (equal left right))))

(defun prepare-select-project-set (targets order input-width distinct-p &optional order-positions)
  "Match C's intermediate ProjectSet deduplication when SRFs need projection."
  (let* ((calls (make-array 0 :adjustable t :fill-pointer 0))
         (remaining-positions order-positions)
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
                          :typmod -1 :table-oid 0 :attnum 0 :set-function-expression form :row-type-oid (expression-named-row-type-oid form))))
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
                               (if order-positions
                                   (pop remaining-positions)
                                   (or (position (car item) targets
                                                 :key (lambda (target) (getf target :expr)) :test #'eq)
                                       (position (car item) targets
                                                 :key (lambda (target) (getf target :expr))
                                                 :test #'selected-expression-equal-p))))
                             (expression (if position
                                             (annotate-expression-collation
                                              (list :sort-output (1+ position)
                                                    :type (getf (nth position result-targets) :type)
                                                    :typmod (getf (nth position result-targets) :typmod))
                                              (expr-collation (car item)) nil)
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
       (eq (getf (cddr left) :aggregate-output) (getf (cddr right) :aggregate-output))
       (= (second left) (second right))
       (eq (expr-type left) (expr-type right))
       (= (expr-typmod left) (expr-typmod right))
       (= (expr-collation left) (expr-collation right))
       (= (or (getf left :table-oid) 0)
          (or (getf right :table-oid) 0))
       (= (or (getf left :attnum) 0)
          (or (getf right :attnum) 0))))

(defun group-column-position (expr group-keys)
  (position expr group-keys :test #'same-group-column-p))

(defun same-group-key-p (left right)
  "Compare grouping expressions independently of transient subquery and whole-row metadata."
  (or (selected-expression-equal-p left right)
      (and (eq (first left) (first right))
           (some-local-plan-expression
            (lambda (node walk)
              (declare (ignore walk))
              (member (first node) '(:subplan :whole-row :tableoid)))
            left)
           (equal (subquery-semantic-key left) (subquery-semantic-key right)))))

(defun json-equality-or-order-error (type ordering-p)
  (ereport "42883" "could not identify an ~a operator for type ~a"
           (if ordering-p "ordering" "equality")
           (if (eq type :json-array) "json[]" "json")))

(defun require-sql-equality-operator (type)
  "Check whether a grouping or duplicate-elimination key supports equality."
  (case type
    ((:json :json-array) (json-equality-or-order-error type nil))
    ((:cstring :cstring-array)
     (ereport "42883" "could not identify an equality operator for type ~a"
              (if (eq type :cstring-array) "cstring[]" "cstring")))))

(defun require-sql-ordering-operator (type)
  "Reject sort keys without a default ordering operator during analysis."
  (cond ((member type '(:json :json-array))
         (json-equality-or-order-error type t))
        ((or (member type '(:cstring :cstring-array))
             (sql-hash-only-type-p type))
         (ereport "42883" "could not identify an ordering operator for type ~a"
                  (sql-type-display-name type)))))

(defun analyze-group-key-expression (raw scope)
  "Analyze a grouping expression, defaulting bare protocol parameters to text."
  (cond ((eq (first raw) :col) raw)
        ((and *query-parameter-types* (untyped-query-parameter-p raw))
         (resolve-deferred-query-parameter raw :text scope))
        (t (let ((*aggregate-disallowed-context* "GROUP BY"))
             (analyze-expr raw scope)))))

(defun resolve-group-key-target (ast scope target-provider target-expression)
  "Resolve SQL92 target references. A local input column takes precedence over an alias."
  (case (first ast)
    ((:numeric-literal :bool :bit-literal)
     (ereport "42601" "non-integer constant in GROUP BY"))
    (:const
     (let ((ordinal (second ast)))
       ;; C classifies the unsigned token before folding a leading minus.
       (unless (and (integerp ordinal) (<= (abs ordinal) +int4-max+))
         (ereport "42601" "non-integer constant in GROUP BY"))
       (let ((targets (funcall target-provider)))
         (unless (<= 1 ordinal (length targets))
           (ereport "42P10" "GROUP BY position ~d is not in select list" ordinal))
         (nth (1- ordinal) targets))))
    (:column
     (when (and (not (third ast))
                (not (and (string= (second ast) "tableoid")
                          (some (lambda (relation) (select-catalog-tableoid relation scope))
                                (select-scope-system-column-relations scope))))
                (not (find (second ast) (select-scope-columns scope)
                           :key #'select-column-name :test #'string=)))
       (let* ((name (second ast))
              (matches (remove-if-not (lambda (target)
                                        (equal name (or (getf target :alias) (getf target :name)
                                                        (target-default-name (getf target :expr)))))
                                      (funcall target-provider)))
              (first (first matches)))
         (when (rest matches)
           (let ((expression (funcall target-expression first)))
             (dolist (target (rest matches))
               (unless (same-group-key-p expression (funcall target-expression target))
                 (ereport "42702" "GROUP BY ~s is ambiguous" name)))))
         first)))))

(defun check-selected-group-key (expression)
  "Reject aggregates and windows owned by this query in a selected grouping key."
  (flet ((reject-aggregate ()
           (ereport "42803" "aggregate functions are not allowed in GROUP BY")))
    (some-local-plan-expression
     (lambda (form walk)
       (case (first form)
         (:col
          (when (getf (cddr form) :aggregate-output) (reject-aggregate)))
         (:window-ref
          (ereport "42P20" "window functions are not allowed in GROUP BY"))
         (:outer-ref (values nil t))
         (:subplan
          (let ((descriptor (second form)))
            (visit-prepared-query-expressions
             (lambda (part level)
               (when (and (eq (first part) :outer-ref) (= (second part) level)
                          (eq (first (third part)) :col)
                          (getf (cddr (third part)) :aggregate-output))
                 (reject-aggregate)))
             (sql-subplan-prepared descriptor) 1)
            (values (funcall walk (sql-subplan-test descriptor)) t)))))
     expression)))

(defun require-sort-group-collation (expression &optional defer-projected-p)
  "Reject a sort or grouping key whose collatable inputs disagree."
  (when (and (not (and defer-projected-p (member (first expression) '(:col :outer-ref))))
             (plusp (sql-type-collation-oid (expr-type expression)))
             (zerop (expr-collation expression)))
    (ereport "42P21" "collation mismatch between implicit collations"
             :hint "You can choose the collation by applying the COLLATE clause to one or both expressions."))
  expression)

(defun resolve-collated-arm-target (target scope)
  "Type a collated set-arm output when its own ORDER BY or GROUP BY selects it."
  (let* ((expression (getf target :expr))
         (occurrence (when (eq (first expression) :const)
                       (getf (cddr expression) :pending-collated-arm-occurrence))))
    (when occurrence
      (let ((resolved (resolve-deferred-query-parameter occurrence :text scope)))
        (multiple-value-bind (oid explicit-p) (expr-collation occurrence)
          (annotate-expression-collation resolved oid explicit-p))
        (setf (getf (cddr occurrence) :type) :text
              (getf target :expr) resolved)))))

(defun analyze-group-keys (group-asts scope &optional targets analyzed-targets unresolved order)
  "Resolve grouping keys after earlier clauses have assigned parameter types."
  (let ((keys nil) (expanded-targets nil))
    (labels ((select-targets ()
               (or analyzed-targets expanded-targets
                   (setf expanded-targets (expand-select-targets targets scope))))
             (target-expression (target)
               (if analyzed-targets
                   (getf target :expr)
                   (analyze-group-key-expression (getf target :expr) scope)))
             (target-key (target)
               (let ((expression (or (when analyzed-targets (resolve-collated-arm-target target scope))
                                     (target-expression target))))
                 (when analyzed-targets
                   (check-selected-group-key expression)
                   (let ((raw (cdr (assoc target unresolved))))
                     (when raw
                       (setf expression (resolve-deferred-query-parameter raw :text scope)
                             (getf target :expr) expression))))
                 expression)))
      (dolist (ast group-asts)
        (let* ((target (resolve-group-key-target ast scope #'select-targets #'target-expression))
               (expr (if target (target-key target)
                         (let ((key (analyze-group-key-expression ast scope)))
                           (or (car (find key order :key #'car :test #'same-group-key-p))
                               key)))))
          (require-sql-equality-operator (expr-type expr))
          (when (analyzed-expression-contains-set-p expr)
            (ereport "0A000" "set-returning functions are not supported in GROUP BY"))
          (require-sort-group-collation expr t)
          (unless (member expr keys :test #'same-group-key-p)
            (push expr keys)))))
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

(defun native-aggregate-window-binding (raw)
  "Read the native identity already assigned to a saved or prepared call."
  (or (view-call-site-binding raw)
      (and *prepared-routine-bindings*
           (let ((calls (prepared-routine-bindings-calls *prepared-routine-bindings*)))
             (when calls (gethash raw calls))))))

(defun native-aggregate-window-name-visible-p (raw &optional prokind)
  "Resolve the namespace before classifying a fresh aggregate or window call."
  (let ((schema (getf (cdddr raw) :schema))
        (binding (native-aggregate-window-binding raw)))
    (cond ((and (consp binding) (eq (first binding) :native-aggregate-window))
           (or (null prokind)
               (eql prokind (sql-native-procedure-kind (second binding)))))
          ((or (native-scalar-call-binding-p binding)
               (pg-routine-p binding)
               (and (consp binding) (integerp (first binding)))) nil)
          ((and (or (eq binding :native) (not (native-call-namespace-overrides-p)))
                (member schema '(nil "pg_catalog") :test #'equal)) t)
          (t (let ((name (second raw))
                   (schemas (if schema (list schema) (effective-sql-search-path))))
               (some (lambda (descriptor)
                       (and (or (null prokind) (eql prokind (native-implementation-prokind descriptor)))
                            (member (native-implementation-schema descriptor) schemas :test #'equal)))
                     (native-aggregate-window-catalog-candidates name)))))))

(defun aggregate-call-kind-for-name (canonical-name arguments within-group-p)
  "Identify the execution family of an aggregate by its canonical catalog name."
  (cond ((equal canonical-name "count") (if arguments :count-expr :count))
        (within-group-p
         (or (cdr (assoc canonical-name '(("mode" . :mode) ("percentile_disc" . :percentile-disc)
                                          ("percentile_cont" . :percentile-cont))
                         :test #'equal))
             (cdr (assoc canonical-name +hypothetical-aggregate-kinds+ :test #'equal))))
        (t (cdr (assoc canonical-name
                       '(("array_agg" . :array-agg) ("json_agg" . :json-agg)
                         ("string_agg" . :string-agg) ("sum" . :sum)
                         ("min" . :min) ("max" . :max) ("avg" . :avg))
                       :test #'equal)))))

(defun raw-aggregate-kind (form)
  (cond ((and (consp form) (eq (first form) :count-star)) :count)
        ((and (consp form) (eq (first form) :func))
         (let ((kind (aggregate-call-kind-for-name (second form) (third form)
                                                   (getf (cdddr form) :call-within-group))))
           (when (and kind (native-aggregate-window-name-visible-p form #\a)) kind)))))

(defun aggregate-window-call-name (kind)
  "Return the catalog name of a grouped or window-plan call."
  (when (hypothetical-aggregate-kind-p kind)
    (return-from aggregate-window-call-name (car (hypothetical-aggregate-kind-p kind))))
  (ecase kind
    ((:count :count-expr) "count")
    (:sum "sum")
    (:avg "avg")
    (:min "min")
    (:max "max")
    (:string-agg "string_agg")
    (:array-agg "array_agg")
    (:json-agg "json_agg")
    (:mode "mode")
    (:percentile-disc "percentile_disc")
    (:percentile-cont "percentile_cont")
    (:row-number "row_number")
    (:rank "rank")
    (:dense-rank "dense_rank")
    (:percent-rank "percent_rank")
    (:cume-dist "cume_dist")
    (:ntile "ntile")
    (:lead "lead")
    (:lag "lag")
    (:first-value "first_value")
    (:last-value "last_value")
    (:nth-value "nth_value")))

(defun aggregate-window-call-arguments (kind input)
  (case kind
    ((:count :row-number :rank :dense-rank :percent-rank :cume-dist) nil)
    (:string-agg (second input))
    ((:lead :lag :first-value :last-value :nth-value) input)
    (otherwise (list input))))

(defun aggregate-window-input-signature (kind input &optional direct-args)
  "Return the catalog signature chosen for the analyzed transition input."
  (case kind
    (:count-expr '(:any))
    ((:json-agg :mode) '(:anyelement))
    (:percentile-disc (list (expr-type (first direct-args)) :anyelement))
    (:percentile-cont (list (expr-type (first direct-args)) (expr-type input)))
    ((:hypothetical-rank :hypothetical-dense-rank :hypothetical-percent-rank :hypothetical-cume-dist)
     '(:variadic-any))
    (:array-agg (if (array-aggregate-element-type (expr-type input))
                    '(:anyarray)
                    '(:anynonarray)))
    ((:min :max) (list (if (member (expr-type input) '(:varchar :name)) :text (expr-type input))))
    ((:count :row-number :rank :dense-rank :percent-rank :cume-dist) nil)
    (:string-agg (mapcar #'expr-type (second input)))
    ((:lead :lag :first-value :last-value :nth-value) (case (length input)
                                                        (1 '(:anyelement))
                                                        (2 '(:anyelement :int4))
                                                        (3 '(:anycompatible :int4 :anycompatible))))
    (otherwise (list (expr-type input)))))

(defun record-aggregate-window-call (raw kind input &optional direct-args selected-oid)
  "Retain the canonical native OID for saved and prepared calls."
  (let* ((name (aggregate-window-call-name kind))
         (oid (or selected-oid
                  (third (native-procedure-entry name
                                                 (aggregate-window-input-signature kind input direct-args)))))
         (saved (native-aggregate-window-binding raw)))
    (unless oid
      (ereport "XX000" "cache lookup failed for native aggregate or window function ~a" name))
    (when (and (consp saved) (eq (first saved) :native-aggregate-window)
               (not (eql oid (second saved))))
      (ereport "XX000" "saved aggregate or window function ~a changed identity" name))
    (when (and (native-call-namespace-overrides-p) (not (native-call-binding-p saved)))
      (let* ((schema (getf (cdddr raw) :schema))
             (raw-name (if (eq (first raw) :func) (second raw) name))
             (namespace (sql-regnamespace-output (sql-native-routine-namespace-oid oid))))
        (unless (and (equal raw-name (sql-native-routine-visible-name oid name))
                     (member namespace (if schema (list schema) (effective-sql-search-path)) :test #'equal))
          (ereport "42883" "function ~@[~a.~]~a(~a) does not exist"
                   schema raw-name (call-signature (aggregate-window-call-arguments kind input))))))
    (when (and (eq (first raw) :func) (or *prepared-routine-bindings* *view-routine-bindings*))
      (let ((identity (list :native-aggregate-window oid)))
        (record-prepared-routine-selection raw identity)
        (record-view-call-site-binding raw identity)))
    oid))

(defun aggregate-call-candidates (name arity)
  "Return the native signatures that compete with stored scalar overloads."
  (loop for descriptor in +native-aggregate-window-descriptors+
        when (and (string= name (scalar-builtin-name descriptor))
                  (= arity (length (scalar-builtin-argument-types descriptor))))
          collect descriptor))

(defun native-aggregate-window-catalog-candidates (name &optional arity)
  "Return canonical aggregate and window descriptors for a visible catalog name."
  (loop for (canonical-name types) in (visible-native-procedure-entries name)
        for descriptor = (when (or (null arity) (= arity (length types)))
                           (find-native-aggregate-window-descriptor canonical-name types))
        when descriptor collect descriptor))

(defun visible-native-aggregate-window-candidates (raw name arity)
  "Select fresh candidates by catalog identity or retain the previously bound OID."
  (let ((binding (native-aggregate-window-binding raw)))
    (cond
      ((and (consp binding) (eq (first binding) :native-aggregate-window))
       (multiple-value-bind (native metadata) (sql-native-procedure-by-oid (second binding))
         (when (and native (= arity (length (second metadata))))
           (list native))))
      ((eq binding :native) (aggregate-call-candidates name arity))
      (t
       (let* ((visible-name (if (eq (first raw) :func) (second raw) name))
              (candidates
                (if (native-call-namespace-overrides-p)
                    (native-aggregate-window-catalog-candidates visible-name arity)
                    (aggregate-call-candidates name arity))))
         (visible-native-call-candidates candidates (getf (cdddr raw) :schema)))))))

(defun rank-aggregate-name-overloads (expr scope stored)
  "Rank stored scalar and native aggregate signatures visible to the call."
  (let* ((name (second expr))
         (raw (third expr))
         (binding (native-aggregate-window-binding expr))
         (options (if (and (consp binding) (eq (first binding) :native-aggregate-window))
                      (list* :schema (sql-regnamespace-output
                                      (sql-native-routine-namespace-oid (second binding)))
                             (cdddr expr))
                      (cdddr expr)))
         (filter nil)
         (before-lookup (when (getf (cdddr expr) :call-filter)
                          (lambda () (setf filter (analyze-aggregate-filter expr scope)))))
         (native (visible-native-aggregate-window-candidates expr name (length raw))))
    (if (find :named-arg raw :key #'first)
        (multiple-value-bind (result arguments builtin argument-order)
            (rank-mixed-named-routines name raw scope stored native options
                                       :aggregate-p t :before-lookup before-lookup)
          (values result arguments builtin (make-list (length arguments)) argument-order filter))
        (multiple-value-bind (stored builtins)
            (visible-positional-routine-overloads stored native (length raw) (getf options :schema)
                                                  (getf options :variadic))
          (multiple-value-bind (result arguments ranked unresolved)
              (rank-mixed-positional-routines name raw scope stored builtins options t before-lookup)
            (values result arguments ranked unresolved nil filter))))))

(defun analyze-competing-stored-aggregate-name (expr scope)
  "Return the scalar expression when a stored overload wins an aggregate name."
  (let* ((name (second expr))
         (raw (third expr))
         (schema (getf (cdddr expr) :schema))
         (binding (native-aggregate-window-binding expr)))
    (cond
      ((and (native-call-binding-p binding) (find :named-arg raw :key #'first))
       (multiple-value-bind (result arguments builtin unresolved argument-order filter)
           (rank-aggregate-name-overloads expr scope nil)
         (declare (ignore result builtin))
         (values nil arguments unresolved argument-order filter)))
      ((native-call-binding-p binding) nil)
      (binding (analyze-scalar-call-site expr scope))
      (t
       (let ((candidates
               (unless (and *backend* (backend-startup-user *backend*)
                            (rewind-restricted-sql-session-p))
                 (stored-routine-candidates name schema (length raw)))))
         (multiple-value-bind (result arguments builtins unresolved argument-order filter)
             (when (or candidates (find :named-arg raw :key #'first))
               (rank-aggregate-name-overloads expr scope candidates))
           (declare (ignore builtins))
           (unless result
             (return-from analyze-competing-stored-aggregate-name
               (values nil arguments unresolved argument-order filter)))
           (reject-scalar-call-aggregate-decorations expr)
           (let* ((properties (cdddr result))
                  (oid (getf properties :routine-oid))
                  (signature (getf properties :routine-signature)))
             (record-view-call-site-binding expr (cons oid signature))
             (record-prepared-routine-selection expr
                                                (find oid candidates :key #'pg-routine-oid))
             result)))))))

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

(defun analyzed-native-call-volatility (call)
  "Use exact native metadata, with conservative family lookup for older calls."
  (let ((name (second call))
        (signature (getf (cdddr call) :builtin-argument-types :unbound)))
    (unless (getf (cdddr call) :routine-signature)
      (if (eq signature :unbound)
          (scalar-builtin-family-volatility name)
          (let ((builtin (find-scalar-builtin-signature name signature)))
            (and builtin (scalar-builtin-volatility builtin)))))))

(defun analyzed-function-volatile-p (call)
  "Treat stored and unclassified calls as volatile for planner transformations.
Routine replacement preserves the OID but can change volatility."
  (or (getf (cdddr call) :routine-oid)
      (not (member (scalar-builtin-family-volatility (second call)) '(:immutable :stable)))))

(defun analyzed-expression-volatile-p (form)
  "Only known stable or immutable builtins may share an aggregate transition."
  (some-local-plan-expression
   (lambda (node walk)
     (declare (ignore walk))
     (or (eq (first node) :subplan)
         (and (eq (first node) :func) (analyzed-function-volatile-p node))))
   form))

(defun analyze-string-aggregate-input (raw scope &optional analyzed-arguments unresolved before-lookup selected)
  "Resolve both string_agg arguments together and keep them paired for planning."
  (let ((*inside-aggregate-input-p* t))
    (multiple-value-bind (arguments names deferred)
        (if analyzed-arguments
            (values analyzed-arguments nil
                    (mapcar (lambda (input pending) (and pending input)) (third raw) unresolved))
            (analyze-catalog-call-inputs (third raw) scope :defer-untyped-p t
                                                           :before-named-validation before-lookup))
      (declare (ignore names))
      (let* ((preferred (if (find :bytea arguments :key #'expr-type) :bytea :text))
             (candidates (when (native-call-namespace-overrides-p)
                           (visible-native-aggregate-window-candidates raw "string_agg" 2)))
             (type (cond
                     (selected (first (scalar-builtin-argument-types selected)))
                     ((or (null candidates)
                          (find preferred candidates
                                :key (lambda (descriptor) (first (scalar-builtin-argument-types descriptor)))))
                      preferred)
                     (t (first (scalar-builtin-argument-types (first candidates)))))))
        (unless (and (= (length arguments) 2)
                     (loop for arg in arguments for pending in deferred
                           always (or pending (in-unknown-constant-p arg)
                                      (sql-implicit-coercion-p (expr-type arg) type))))
          (ereport "42883" "function string_agg(~a) does not exist" (call-signature arguments)))
        (let* ((originals (loop for arg in arguments for pending in deferred
                                collect (if pending (resolve-deferred-query-parameter pending type scope) arg)))
               (inputs (mapcar (lambda (arg) (coerce-common-expression arg type)) originals)))
          (values (list :array inputs :type (sql-array-type type) :typmod -1 :multidims nil)
                  type originals))))))

(defun array-aggregate-element-type (type)
  "Return the element type of an array or a catalog vector accepted by ARRAY_AGG."
  (or (sql-array-element-type type)
      (case type (:int2vector :int2) (:oidvector :oid))))

(defun relocated-numeric-aggregate-transition (raw kind argument unknown-p)
  "Select an admitted transition after filtering out moved overloads."
  (when (and (member kind '(:sum :avg :min :max))
             (native-call-namespace-overrides-p))
    (let* ((name (second raw))
           (candidates (visible-native-aggregate-window-candidates raw name 1)))
      (cond (unknown-p
             (when (/= (length candidates) (length (aggregate-call-candidates name 1)))
               (resolve-scalar-builtin name candidates
                                       (list (or argument (list :const +null+ :type :text))))))
            (t (or (find (aggregate-window-input-signature kind argument) candidates
                         :test #'equal :key #'scalar-builtin-canonical-signature)
                   (resolve-scalar-builtin name candidates (list argument))))))))

(defun analyze-aggregate-input (raw scope kind &optional analyzed-arguments unresolved window-p before-lookup selected)
  "Resolve supported pg_aggregate signatures before transition setup."
  (when (and (not (and window-p analyzed-arguments))
             (find :named-arg (third raw) :key (lambda (argument) (and (consp argument) (first argument)))))
    (ereport "0A000" "aggregates cannot use named arguments"))
  (when (eq kind :count)
    (when before-lookup (funcall before-lookup))
    (unless (or (eq (first raw) :count-star) (getf (cdddr raw) :call-star))
      (ereport "42809" "~@[~a.~]~a(*) must be used to call a parameterless aggregate function"
               (getf (cdddr raw) :schema) (second raw)))
    (return-from analyze-aggregate-input (values nil :int8)))
  (when (eq kind :string-agg)
    (return-from analyze-aggregate-input
      (analyze-string-aggregate-input raw scope analyzed-arguments unresolved before-lookup selected)))
  (unless (= 1 (length (third raw)))
    (let ((arguments
            (if analyzed-arguments
                (progn
                  (when before-lookup (funcall before-lookup))
                  analyzed-arguments)
                (analyze-catalog-call-inputs
                 (third raw) scope :defer-untyped-p t :before-named-validation before-lookup))))
      (ereport "42883" "function ~@[~a.~]~a(~a) does not exist"
               (getf (cdddr raw) :schema) (second raw) (call-signature arguments))))
  (let* ((*inside-aggregate-input-p* t)
         (input (first (third raw)))
         (untyped-p (or (first unresolved)
                        (and (null selected) *query-parameter-types* (untyped-query-parameter-occurrence-p input))))
         ;; Keep an unknown input available for overload selection without
         ;; asking ANALYZE-EXPR to resolve an untyped parameter prematurely.
         (argument (cond ((and untyped-p (eq kind :count-expr))
                          (analyze-type-neutral-expression input scope (first unresolved)))
                         (untyped-p (resolve-deferred-parameter-collation input) nil)
                         (analyzed-arguments (first analyzed-arguments))
                         (t (analyze-expr input scope))))
         (unknown-p (progn (when before-lookup (funcall before-lookup))
                           (or untyped-p (in-unknown-constant-p argument))))
         (transition (when (member kind '(:min :max :sum :avg))
                       (or selected (relocated-numeric-aggregate-transition raw kind argument unknown-p))))
         (original argument)
         (argument
           (cond ((and transition
                       (or unknown-p
                           (not (equal (aggregate-window-input-signature kind argument)
                                       (scalar-builtin-canonical-signature transition)))))
                  (let ((type (first (scalar-builtin-argument-types transition))))
                    (if untyped-p
                        (resolve-deferred-query-parameter input type scope)
                        (coerce-scalar-builtin-argument argument type))))
                 ((and unknown-p (member kind '(:min :max)))
                  (if untyped-p
                      (resolve-deferred-query-parameter input :text scope)
                      (coerce-common-expression argument :text)))
                 ((and unknown-p (eq kind :array-agg) (native-call-namespace-overrides-p)
                       (= 1 (length (visible-native-aggregate-window-candidates raw "array_agg" 1))))
                  (ereport "42804" "could not determine polymorphic type because input has type unknown"))
                 ((and unknown-p (member kind '(:sum :avg :array-agg)))
                  (ereport "42725" "function ~a(unknown) is not unique" (second raw)))
                 ((and untyped-p (eq kind :json-agg))
                  (ereport "42804" "could not determine polymorphic type because input has type unknown"))
                 (t argument)))
         (type (expr-type argument)))
    (ecase kind
      (:count-expr (values argument :int8))
      ((:min :max :sum :avg)
       (let* ((name (second raw))
              (descriptor (or transition
                              (find-native-aggregate-window-descriptor
                               (aggregate-window-call-name kind)
                               (aggregate-window-input-signature kind argument)))))
         (unless descriptor
           (ereport "42883" "function ~a(~a) does not exist" name (typed-arg-name argument)))
         (values argument (scalar-builtin-result-type descriptor)
                 (when (and transition original (not (eq argument original)))
                   (list original)))))
      (:json-agg
       (check-json-conversion-input argument)
       (values argument :json))
      (:array-agg
       (let ((array-type (if (array-aggregate-element-type type) type (sql-array-type type))))
         (unless array-type
           (ereport "0A000" "array_agg does not support input type ~a" (typed-arg-name argument)))
         (values argument array-type))))))

(defun aggregate-order-argument-position (expression slots originals)
  "Match SQL99 sort keys against arguments without their implicit casts.
An unknown literal is converted in place by C; compare its typed value."
  (loop for slot in slots
        for position from 0
        for original = (nth position originals)
        when (cond
               ((null original) (selected-expression-equal-p expression slot))
               ((in-unknown-constant-p original)
                (and (eq (first expression) :const)
                     (not (in-unknown-constant-p expression))
                     (eq (expr-type expression) (expr-type slot))
                     (eql (expr-typmod expression) (expr-typmod slot))
                     (if (eq (expr-type slot) :bytea)
                         (equalp (second expression) (second slot))
                         (equal (second expression) (second slot)))
                     (= (expr-collation expression) (expr-collation slot))
                     (eq (nth-value 1 (expr-collation expression))
                         (nth-value 1 (expr-collation slot)))))
               (t (selected-expression-equal-p expression original)))
          return position))

(defun analyze-aggregate-sort (raw scope kind input originals)
  "Build sort slots and mark transitions that can pass a single datum directly."
  (let* ((options (cdddr raw))
         (distinct-p (getf options :call-distinct))
         (ordered-set-p (or (member kind '(:mode :percentile-disc :percentile-cont))
                            (hypothetical-aggregate-kind-p kind)))
         (order (getf options (if ordered-set-p :call-within-group :call-order)))
         (arguments (cond (ordered-set-p originals)
                          ((eq kind :string-agg) (second input))
                          (input (list input))))
         (slots (copy-list arguments))
         (keys nil)
         (*inside-aggregate-input-p* t))
    (labels ((sort-type (expression)
               ;; PostgreSQL supplies text when the sort or DISTINCT uses
               ;; this exact unknown occurrence as a key.
               (when (and (eq (first expression) :parameter)
                          (eq (expr-type expression) :unknown))
                 (resolve-deferred-query-parameter expression :text scope)
                 (setf (getf (cddr expression) :type) :text))
               (expr-type (require-sort-group-collation expression t)))
             (key (position type direction expression &optional explicit-p)
               (unless (assoc position keys)
                 (unless explicit-p (require-sql-ordering-operator type))
                 (let* ((oid (expr-collation expression))
                        (entry (list position type direction)))
                   (push (if (= oid (sql-type-collation-oid type))
                             entry
                             (nconc entry (list oid)))
                         keys))))
             (direction (item)
               (let ((using (getf item :using)))
                 (if using
                     (let ((descending (member using '((">") ("pg_catalog" ">")) :test #'equal)))
                       (unless (or descending (member using '(("<") ("pg_catalog" "<")) :test #'equal))
                         (if (and (or (null (cdr using))
                                      (and (null (cddr using)) (string= (first using) "pg_catalog")))
                                  (member (car (last using)) '("=" "<>" "!=" "<=" ">=") :test #'string=))
                             (ereport "42809" "operator ~a is not a valid ordering operator" (car (last using)))
                             (ereport "0A000" "unsupported aggregate ordering operator")))
                       (analyzed-order-direction (list :desc (not (null descending))
                                                       :nulls (getf item :nulls))))
                     (analyzed-order-direction item)))))
      (loop for item in order for sort-position from 0
            do
               (let* ((expression (if ordered-set-p (nth sort-position arguments)
                                      (analyze-type-neutral-expression (getf item :expr) scope)))
                      (position (if ordered-set-p sort-position
                                    (aggregate-order-argument-position expression slots originals)))
                      (type (sort-type (if position (nth position slots) expression))))
                 (when (and position (eq (first expression) :parameter)
                            (eq (expr-type expression) :unknown))
                   ;; The sort reference was replaced with the argument occurrence.
                   (setf (getf (cddr expression) :type) type))
                 (when (or (not (getf item :using)) (member type '(:json :json-array)))
                   (require-sql-ordering-operator type))
                 (unless position
                   (when distinct-p
                     (ereport "42P10" "in an aggregate with DISTINCT, ORDER BY expressions must appear in argument list"))
                   (setf position (length slots)
                         slots (append slots (list expression))))
                 (let ((direction (direction item)))
                   (when (and (getf item :using) (member type '(:xid :cstring)))
                     (let ((name (string-downcase (symbol-name type))))
                       (ereport "42883" "operator does not exist: ~a ~a ~a"
                                name (car (last (getf item :using))) name)))
                   (key position type direction (nth position slots) (getf item :using)))))
      (when distinct-p
        (loop for argument in arguments for position from 0
              do (key position (sort-type argument) nil argument))))
    (list* :keys (nreverse keys)
           :order-inputs (nthcdr (if ordered-set-p 1 (length arguments)) slots)
           :distinct-width (and distinct-p (length arguments))
           (when (and arguments (not (eq kind :string-agg)) (null (rest slots)))
             (list :scalar-input-p t)))))

(defun aggregate-collation-inputs (kind input)
  "Unpack the value and delimiter stored together by string_agg."
  (case kind
    (:string-agg (second input))
    ((:lead :lag :first-value :last-value :nth-value) input)
    (otherwise (list input))))

(defun analyze-aggregate-filter (raw scope)
  "Analyze a Boolean FILTER at the aggregate call's syntactic query level."
  (let ((predicate (getf (cdddr raw) :call-filter))
        (frame *select-analysis-frame*)
        (*select-set-functions-allowed-p* nil))
    (when predicate
      (if frame
          (let ((kind (getf frame :kind)))
            (unwind-protect
                 (progn
                   (setf (getf frame :kind) :filter)
                   (analyze-boolean-operand predicate scope "FILTER"))
              (setf (getf frame :kind) kind)))
          (analyze-boolean-operand predicate scope "FILTER")))))

(defun local-window-reference-p (expression)
  "Recognize a window operand owned by this query level."
  (and *select-window-functions* (plusp (length *select-window-functions*))
       (some-local-plan-expression
        (lambda (form walk)
          (declare (ignore walk))
          (eq (first form) :window-ref))
        expression)))

(defun check-aggregate-cte-depth (owner-depth cte-depth cte-name)
  "Reject references that cannot follow a lifted aggregate to its owning query."
  (when (and cte-depth (< cte-depth owner-depth))
    (ereport "0A000" "outer-level aggregate cannot use a nested CTE"
             :detail (format nil "CTE ~s is below the aggregate's semantic level." cte-name))))

(defun validate-ordered-set-direct-scope (direct-args depth)
  "Check direct arguments without letting them determine aggregate ownership."
  (dolist (argument direct-args)
    (when (analyzed-expression-contains-set-p argument)
      (ereport "0A000" "aggregate function calls cannot contain set-returning function calls"
               :hint "You might be able to move the set-returning function into a LATERAL FROM item."))
    (when (local-window-reference-p argument)
      (ereport "42803" "aggregate function calls cannot contain window function calls"))
    (multiple-value-bind (owner nested variable cte-depth cte-name) (aggregate-input-owner-depth argument)
      (declare (ignore owner))
      (when (and variable (< variable depth))
        (ereport "42803" "outer-level aggregate cannot contain a lower-level variable in its direct arguments"))
      (when (and nested (<= nested depth))
        (ereport "42803" "aggregate function calls cannot be nested"))
      (check-aggregate-cte-depth depth cte-depth cte-name))))

(defun ordered-set-result-type (kind input direct-args)
  "Use the sort operand's type, with the corresponding array type for multiple fractions."
  (when (hypothetical-aggregate-kind-p kind)
    (return-from ordered-set-result-type
      (if (member kind '(:hypothetical-rank :hypothetical-dense-rank)) :int8 :float8)))
  (let ((type (expr-type input)))
    (if (eq (expr-type (first direct-args)) :float8-array)
        (or (sql-array-type type)
            (ereport "42704" "could not find array type for data type ~a" (sql-type-display-name type)))
        type)))

(defun check-aggregate-call-owner (owner input sort depth nested-depth arguments-preanalyzed)
  "Check nesting and placement after determining the aggregate's semantic owner."
  (when (or (local-window-reference-p input)
            (some #'local-window-reference-p (getf sort :order-inputs)))
    (ereport "42803" "aggregate function calls cannot contain window function calls"))
  (cond
    ((and owner (not (member (getf owner :kind) '(:select-target :order-by :having :window))))
     (ereport "42803" "aggregate functions are not allowed in ~a"
              (case (getf owner :kind)
                (:filter "FILTER")
                (:group-by "GROUP BY")
                (:window-frame-range "window RANGE")
                (t "this expression"))))
    ((and (null owner) *aggregate-disallowed-context*)
     (ereport "42803" "aggregate functions are not allowed in ~a" *aggregate-disallowed-context*)))
  (when (or (and owner (getf owner :inside-input))
            (and arguments-preanalyzed (eql nested-depth depth)))
    (ereport "42803" "aggregate function calls cannot be nested")))

(defun analyze-aggregate-call (raw scope &optional analyzed-arguments unresolved analyzed-filter ordered-set-kind direct-args selected)
  ;; Semantic ownership follows referenced levels, not merely the syntactic query.
  (unless *select-aggregate-analysis*
    (ereport "42803" "aggregate functions are not allowed in ~a"
             (or *aggregate-disallowed-context*
                 (when *analyzing-call-arguments-p* "CALL arguments")
                 "this expression")))
  (when (and (null *select-analysis-frame*) *inside-aggregate-input-p*)
    (ereport "42803" "aggregate function calls cannot be nested"))
  (when (getf (cdddr raw) :null-treatment)
    (ereport "42809" "aggregate functions do not accept RESPECT/IGNORE NULLS"))
  (let ((kind (or ordered-set-kind
                  (when selected (aggregate-call-kind-for-name (scalar-builtin-name selected) (third raw) nil))
                  (raw-aggregate-kind raw)))
        (frame *select-analysis-frame*)
        (filter analyzed-filter)
        (inside-input-p *inside-aggregate-input-p*))
    (when analyzed-arguments
      (dolist (argument analyzed-arguments)
        (some-local-plan-expression
         (lambda (form walk)
           (declare (ignore walk))
           (when (eq (first form) :set-func)
             (ereport "0A000" "set-returning functions are not allowed in this expression")))
         argument)))
    (multiple-value-bind (input type sort)
        (let ((old (and frame (getf frame :inside-input))))
          (unwind-protect
               (progn
                 (when frame (setf (getf frame :inside-input) t))
                 (multiple-value-bind (argument result-type originals)
                     (if ordered-set-kind
                         (let ((input (first analyzed-arguments)))
                           (values input (ordered-set-result-type kind input direct-args) analyzed-arguments))
                         (analyze-aggregate-input
                          raw scope kind analyzed-arguments unresolved nil
                          (when (and (null filter) (getf (cdddr raw) :call-filter))
                            (lambda ()
                              (let ((*inside-aggregate-input-p* inside-input-p))
                                (when frame (setf (getf frame :inside-input) old))
                                (unwind-protect (setf filter (analyze-aggregate-filter raw scope))
                                  (when frame (setf (getf frame :inside-input) t))))))
                          selected))
                   (values argument result-type
                           (when (or ordered-set-kind (getf (cdddr raw) :call-order) (getf (cdddr raw) :call-distinct))
                             (analyze-aggregate-sort raw scope kind argument originals)))))
            (when frame (setf (getf frame :inside-input) old))))
      (multiple-value-bind (depth nested-depth variable cte-depth cte-name)
          (aggregate-input-owner-depth
           (if (or filter sort)
               (list :array (append (list input) (getf sort :order-inputs) (when filter (list filter))))
               input))
        (declare (ignore variable))
        (let* ((native-oid (record-aggregate-window-call raw kind input direct-args
                                                         (when selected (native-implementation-oid selected))))
               (owner (loop with current = frame repeat depth
                            do (setf current (getf current :parent))
                            finally (return current)))
               (analysis (or owner *select-aggregate-analysis*)))
          (check-aggregate-call-owner owner input sort depth nested-depth analyzed-arguments)
          (check-aggregate-cte-depth depth cte-depth cte-name)
          (when direct-args (validate-ordered-set-direct-scope direct-args depth))
          (when (plusp depth)
            (setf input (rebase-aggregate-input input depth)
                  direct-args (mapcar (lambda (argument) (rebase-aggregate-input argument depth)) direct-args))
            (when filter (setf filter (rebase-aggregate-input filter depth)))
            (when sort
              (setf (getf sort :order-inputs)
                    (mapcar (lambda (expression) (rebase-aggregate-input expression depth))
                            (getf sort :order-inputs)))))
          (let* ((descriptors (getf analysis :descriptors))
                 (direct-key (when direct-args (subquery-semantic-key direct-args)))
                 (existing
                   (when (or (eq *aggregate-order-mode* :existing-only)
                             (and (not (analyzed-expression-volatile-p input))
                                  (not (analyzed-expression-volatile-p filter))
                                  (notany #'analyzed-expression-volatile-p direct-args)
                                  (notany #'analyzed-expression-volatile-p (getf sort :order-inputs))))
                     (position-if (lambda (descriptor)
                                    (and (eql native-oid (getf descriptor :native-oid))
                                         (selected-expression-equal-p input (getf descriptor :input))
                                         (selected-expression-equal-p filter (getf descriptor :aggregate-filter))
                                         (let ((previous (getf descriptor :direct-args)))
                                           (if direct-key (equal direct-key (subquery-semantic-key previous))
                                               (null previous)))
                                         (equal (subquery-semantic-key sort)
                                                (subquery-semantic-key (getf descriptor :aggregate-sort)))))
                                  descriptors)))
                 (index (or existing (length descriptors))))
            (when (and (eq *aggregate-order-mode* :existing-only) (null existing))
              (ereport "42803" "aggregate is not present in the SELECT list"))
            (unless existing
              (vector-push-extend (list* :kind kind :input input :type type :source-expr raw
                                         :aggregate-sort sort :aggregate-filter filter :native-oid native-oid
                                         (when direct-args (list :direct-args direct-args)))
                                  descriptors))
            (let ((reference (append (aggregate-output-ref
                                      (+ (length (getf analysis :group-keys)) index 1) type)
                                     (list :aggregate-output t
                                           :aggregate-key
                                           (make-sql-expression-key
                                            :value (list* :aggregate kind type
                                                          (if sort (list* :ordered-input (subquery-semantic-key input)
                                                                          (subquery-semantic-key sort)
                                                                          (when direct-key (list direct-key)))
                                                              (subquery-semantic-key input))
                                                          (when filter (list (subquery-semantic-key filter)))))))))
              (inherit-expression-collation
               reference (aggregate-collation-inputs kind input))
              (when (getf analysis :group-layout-pending)
                (setf (getf (cddr reference) :aggregate-layout-pending) t)
                (push reference (getf analysis :pending-aggregate-refs)))
              (if (zerop depth) reference
                  (list :outer-ref depth reference :type type :typmod -1)))))))))

(defun install-aggregate-group-layout (analysis group-keys)
  "Place transition outputs after the group keys once the group width is known."
  (let ((width (length group-keys)))
    (dolist (reference (getf analysis :pending-aggregate-refs))
      (let ((position (+ width (second reference))))
        (setf (second reference) position
              (getf (cddr reference) :attnum) position)
        (remf (cddr reference) :aggregate-layout-pending)))
    (setf (getf analysis :group-keys) group-keys
          (getf analysis :pending-aggregate-refs) nil
          (getf analysis :group-layout-pending) nil))
  group-keys)

(defun aggregate-expression-signature (form descriptors)
  "Compare semantic aggregate identities independently of their result slots."
  (cond
    ((atom form) form)
    ((eq (first form) :outer-ref) form)
    ((and (eq (first form) :col) (getf (cddr form) :aggregate-output))
     (let* ((offset (length (getf *select-aggregate-analysis* :group-keys)))
            (descriptor (aref descriptors (- (second form) offset 1))))
       (list :aggregate (getf descriptor :kind) (getf descriptor :input)
             (getf descriptor :aggregate-sort) (getf descriptor :aggregate-filter)
             (getf descriptor :direct-args))))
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

(defun rewrite-aggregate-columns (form group-keys &optional scope direct-argument-p)
  "Rebase grouped input Vars while leaving lifted aggregate result slots intact."
  (cond
    ((atom form) form)
    ((member (first form) '(:outer-ref :window-ref)) form)
    ((member (first form) '(:subplan :whole-row :tableoid))
     (let ((position (position form group-keys :test #'same-group-key-p)))
       (cond (position
              (inherit-expression-collation
               (aggregate-output-ref (1+ position) (expr-type form)) (list form)))
             ((eq (first form) :subplan)
              (rewrite-subplan-group-columns form group-keys scope))
             ((eq (first form) :tableoid)
              (ereport "42803"
                       "column \"tableoid\" must appear in the GROUP BY clause or be used in an aggregate function"))
             (t (ereport "42803"
                         "whole-row reference must appear in the GROUP BY clause or be used in an aggregate function")))))
    ((eq (first form) :col)
     (if (getf (cddr form) :aggregate-output)
         form
         (let ((position (group-column-position form group-keys)))
           (unless position
             (ereport "42803"
                      "column \"~a\" must appear in the GROUP BY clause or be used in an aggregate function"
                      (or (aggregate-input-column-name form scope) "?column?")
                      :detail (when direct-argument-p
                                "Direct arguments of an ordered-set aggregate must use only grouped columns.")))
           (inherit-expression-collation
            (aggregate-output-ref (1+ position) (expr-type form)) (list form)))))
    (t
     (let ((position (position form group-keys :test #'same-group-key-p)))
       (if position
           (inherit-expression-collation
            (aggregate-output-ref (1+ position) (expr-type form)) (list form))
           (map-local-expression-operands
            (lambda (operand) (rewrite-aggregate-columns operand group-keys scope direct-argument-p)) form))))))

(defun deferred-output-parameter-expression (raw parameter mode scope)
  "Keep a provisional output expression until its query boundary chooses a type."
  (let* ((occurrence
           (when (and (eq mode :set-arm) (eq (first raw) :collate))
             (analyze-type-neutral-expression raw scope)))
         (collation (if occurrence (expr-collation occurrence)
                        (resolve-deferred-parameter-collation raw))))
    (annotate-expression-collation
     (cond ((eq mode :text)
            (list :parameter (second parameter) :type :text :typmod -1))
           (occurrence
            ;; C coerces a temporary CollateExpr for set output type and
            ;; collation selection, but leaves the arm's parameter unknown.
            (list :const +null+ :type :text :typmod -1
                  :pending-collated-arm-occurrence occurrence))
           (t (list :const +null+ :type :text :typmod -1 :pending-common-type-parameter raw)))
     collation t)))

(defun analyze-aggregate-targets (raw-targets scope group-keys &optional unknown-output-mode)
  "Analyze targets with query-owned descriptors, or a fresh standalone aggregate context."
  (let* ((*select-aggregate-analysis*
           (or *select-aggregate-analysis*
               (list :group-keys group-keys
                     :descriptors (make-array 0 :adjustable t :fill-pointer 0))))
         (descriptors (getf *select-aggregate-analysis* :descriptors))
         (unresolved nil)
         (targets
           (loop for target in (expand-select-targets raw-targets scope)
                 for before = (length descriptors)
                 for raw = (getf target :expr)
                 for parameter = (if (and unknown-output-mode (eq (first raw) :collate))
                                     (query-parameter-under-collation raw)
                                     raw)
                 for defer-p = (and unknown-output-mode *query-parameter-types*
                                    (not (getf target :type)) (untyped-query-parameter-p parameter))
                 for analyzed = (if defer-p
                                    (analyze-target
                                     target scope
                                     (deferred-output-parameter-expression raw parameter unknown-output-mode scope))
                                    (analyze-expanded-target target scope))
                 when (and defer-p (eq unknown-output-mode :text))
                   do (push (cons analyzed raw) unresolved)
                 unless *defer-group-rewrite-p*
                   do (setf (getf analyzed :expr)
                            (rewrite-aggregate-columns (getf analyzed :expr) group-keys scope))
                 when (some-local-plan-expression
                       (lambda (form walk)
                         (declare (ignore walk))
                         (and (eq (first form) :col) (getf (cddr form) :aggregate-output)))
                       (getf analyzed :expr))
                   do (setf (getf analyzed :source-expr)
                            (aggregate-expression-signature (getf analyzed :expr) descriptors)
                            (getf analyzed :aggregate-index) before
                            (getf analyzed :table-oid) 0 (getf analyzed :attnum) 0)
                 collect analyzed)))
    (values targets (coerce descriptors 'list) descriptors (nreverse unresolved))))

(defun resolve-order-target-position (position targets)
  "Resolve a deferred output parameter when ORDER BY needs its comparison type."
  (when *query-parameter-types*
    (let* ((target (nth position targets))
           (expression (or (resolve-collated-arm-target target nil) (getf target :expr)))
           (parameter (or (pending-common-type-parameter expression)
                          (and (untyped-query-parameter-p expression) expression))))
      (when parameter
        (let ((resolved (resolve-deferred-query-parameter parameter :text nil)))
          (when (eq parameter expression)
            (multiple-value-bind (oid explicit-p) (expr-collation expression)
              (annotate-expression-collation resolved oid explicit-p)))
          (setf (getf target :expr) resolved))
        (setf (getf target :type) :text
              (getf target :typmod) -1))))
  (values position t))

(defun selected-order-target-position (item targets &optional (clause "ORDER BY"))
  "Resolve SQL92 ordinals and aliases; otherwise let the caller analyze expressions."
  (let* ((raw (getf item :expr))
         (aliases (when (and (eq (first raw) :column) (null (third raw)))
                    (remove-if-not (lambda (target) (string= (second raw) (getf target :name)))
                                   targets))))
    (when (and (eq (first raw) :const) (integerp (second raw))
               (<= (abs (second raw)) +int4-max+))
      (unless (<= 1 (second raw) (length targets))
        (if (string= clause "ORDER BY")
            (ereport "42P10" "ORDER BY position is not in select list")
            (ereport "42P10" "~a position ~d is not in select list" clause (second raw))))
      (return-from selected-order-target-position (resolve-order-target-position (1- (second raw)) targets)))
    (when (member (first raw) '(:const :bool :numeric-literal :bit-literal))
      (ereport "42601" "non-integer constant in ~a" clause))
    (when aliases
      (unless (every (lambda (target) (selected-target-equal-p (first aliases) target))
                     (rest aliases))
        (ereport "42702" "~a \"~a\" is ambiguous" clause (second raw)))
      (return-from selected-order-target-position
        (resolve-order-target-position (position (first aliases) targets :test #'eq) targets)))
    ;; A bare unknown parameter is already represented by its projection
    ;; target. Reuse it before asking the expression analyzer for its type.
    (when (and *query-parameter-types* (untyped-query-parameter-p raw))
      (let ((position
              (position-if (lambda (target)
                             (let ((expression (getf target :expr)))
                               (let ((parameter (if (eq (first expression) :parameter)
                                                    expression
                                                    (pending-common-type-parameter expression))))
                                 (and parameter (eql (second parameter) (second raw))))))
                           targets)))
        (when position
          (return-from selected-order-target-position (resolve-order-target-position position targets)))))
    (values nil nil)))

(defun distinct-on-expression-equal-p (left right)
  "Match DISTINCT ON expressions without losing an explicit COLLATE."
  (multiple-value-bind (left-oid left-explicit-p) (expr-collation left)
    (multiple-value-bind (right-oid right-explicit-p) (expr-collation right)
      (and (eql left-oid right-oid)
           (eq left-explicit-p right-explicit-p)
           (or (and (eq (first left) :const) (eq (first right) :const)
                    (eq (expr-type left) (expr-type right))
                    (eql (expr-typmod left) (expr-typmod right))
                    (selected-expression-equal-p (second left) (second right)))
               (selected-expression-equal-p left right))))))

(defun analyze-order-expression (raw scope targets &optional (test #'selected-expression-equal-p))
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
         (expression (if (and *query-parameter-types* (untyped-query-parameter-p raw))
                         (resolve-deferred-query-parameter raw :text scope)
                         (analyze-expr raw scope)))
         (position (position expression targets
                             :key (lambda (target) (getf target :expr))
                             :test test)))
    (if position
        (progn
          (setf *window-key-targets* key-targets)
          (dolist (snapshot snapshots)
            (setf (fill-pointer (car snapshot)) (cdr snapshot)))
          (getf (nth position targets) :expr))
        expression)))

(defun analyze-aggregate-order
    (order scope targets group-keys &optional descriptors allow-new record-positions-p)
  "Analyze ORDER BY in the aggregate context and rewrite grouped columns."
  (let ((*select-aggregate-analysis*
          (if *defer-group-rewrite-p* *select-analysis-frame*
              (list :group-keys group-keys :descriptors
                    (if (vectorp descriptors) descriptors (coerce descriptors 'vector)))))
        (*aggregate-order-mode* (if allow-new :allow-new :existing-only)))
    (flet ((rewrite (expression)
             (rewrite-aggregate-columns expression group-keys scope)))
      (declare (dynamic-extent #'rewrite))
      (analyze-order order scope targets record-positions-p
                     (unless *defer-group-rewrite-p* #'rewrite)))))

(defun analyzed-order-direction (item)
  "Keep default ordering compact and mark explicit nondefault NULL placement."
  (let ((descending-p (getf item :desc)))
    (case (getf item :nulls)
      (:first (if descending-p t :asc-nulls-first))
      (:last (when descending-p :desc-nulls-last))
      (otherwise descending-p))))

(defun analyze-order (order table targets &optional record-positions-p rewrite)
  ;; Earlier hidden ORDER targets also participate in SQL99 expression matching.
  (let ((*select-set-functions-allowed-p* t)
        (seen nil)
        (result nil)
        (positions nil))
    (dolist (item order (values (nreverse result) (nreverse positions)))
      (multiple-value-bind (position selected-p)
          (selected-order-target-position item targets)
        (let* ((expression (if selected-p (getf (nth position targets) :expr)
                               (analyze-order-expression (getf item :expr) table
                                                         (append targets seen)
                                                         (if record-positions-p #'distinct-on-expression-equal-p
                                                             #'selected-expression-equal-p))))
               (target-position
                 (or position
                     (when record-positions-p
                       (position expression targets :key (lambda (target) (getf target :expr))))))
               (duplicate (if record-positions-p
                              (find-if (lambda (target)
                                         (and (eq expression (getf target :expr))
                                              (eql target-position (getf target :order-position))))
                                       seen)
                              (find expression seen :key (lambda (target) (getf target :expr))
                                                    :test #'eq))))
          (unless duplicate
            (push (if record-positions-p (list :expr expression :order-position target-position)
                      (list :expr expression))
                  seen)
            (when record-positions-p (push target-position positions))
            (push (cons (if (and rewrite (not selected-p)) (funcall rewrite expression) expression)
                        (analyzed-order-direction item))
                  result)))))))

(defun sql-type-category (type)
  "Group operands for common-type expression coercion in the supported cast families."
  (cond ((or (member type '(:int2 :int4 :int8 :oid :oid8 :numeric :float4 :float8))
             (pg.sql-types::sql-oid-alias-type-p type)) :numeric)
        ((member type '(:date :time :timetz :timestamp :timestamptz)) :datetime)
        ((member type '(:text :varchar :name)) :string)
        ((or (member type '(:int2vector :oidvector)) (sql-array-element-type type)) :array)
        ((member type '(:char :pg-node-tree)) :internal)
        (t type)))

(defun sql-implicit-coercion-p (source target)
  "The supported implicit pg_cast edges; explicit I/O casts are broader."
  (or (eq source target)
      (pg.sql-types::sql-routine-oid-alias-cast-p source target)
      (and (member source '(:bit :varbit)) (member target '(:bit :varbit)))
      (and (pg.sql-types::sql-oid-alias-type-p target) (member source '(:oid :int2 :int4 :int8)))
      (and (eq target :oid) (pg.sql-types::sql-oid-alias-type-p source))
      (and (eq target :regclass) (member source '(:text :varchar)))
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

(defun sql-assignment-coercion-p (source target)
  "Recognize supported assignment casts, including element-wise array casts."
  (or (sql-implicit-coercion-p source target)
      (and (pg.sql-types::sql-oid-alias-type-p source) (member target '(:int4 :int8)))
      (and (eq source :oid8) (eq target :int8))
      (and (eq source :oid) (eq target :oid8))
      (and (eq target :date) (member source '(:timestamp :timestamptz)))
      (and (eq target :time) (member source '(:timestamp :timestamptz :timetz :interval)))
      (and (eq source :timestamptz) (member target '(:timestamp :timetz)))
      (and (member source '(:json :jsonb)) (member target '(:json :jsonb)))
      (member target '(:text :varchar))
      (and (member target '(:int2 :int4 :int8 :numeric :oid :float4 :float8))
           (member source '(:int2 :int4 :int8 :numeric :oid :float4 :float8)))
      (let ((from (sql-array-element-type source))
            (to (heap-varlena-array-element-type target)))
        (and from to (sql-assignment-coercion-p from to)))))

(defun union-common-type (left right &optional (context "UNION"))
  (let* ((left-type (when (or (getf left :values-common-type-p)
                              (not (in-unknown-constant-p (getf left :expr))))
                      (getf left :type)))
         (right-type (when (or (getf right :values-common-type-p)
                               (not (in-unknown-constant-p (getf right :expr))))
                       (getf right :type)))
         (type (or left-type right-type :text)))
    (when (and left-type right-type (not (eq left-type right-type)))
      (unless (eq (sql-type-category left-type) (sql-type-category right-type))
        (ereport "42804" "~a types ~a and ~a cannot be matched"
                 context (sql-type-display-name left-type) (sql-type-display-name right-type)))
      (when (and (not (member type '(:text :oid :bool)))
                 (sql-implicit-coercion-p left-type right-type)
                 (not (sql-implicit-coercion-p right-type left-type)))
        (setf type right-type)))
    (dolist (source (list left-type right-type))
      (when (and source (not (sql-implicit-coercion-p source type)))
        (ereport "42846" "~a could not convert type ~a to ~a"
                 context (sql-type-display-name source) (sql-type-display-name type))))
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
       (bind-persistent-constant
        (view-constant-source expression)
        (list :const (sql-cast-value (second expression) :text type -1)
              :type type :typmod -1 :explicit-cast t)))
      ((eq source type) (list :col slot :type type :typmod typmod))
      ((and (member source '(:text :varchar)) (member type '(:text :varchar)))
       (list :join-relabel (list :col slot :type source :typmod (getf target :typmod))
             :type type :typmod -1))
      (t (list :cast (list :col slot :type source :typmod (getf target :typmod))
               :type type :typmod -1)))))

(defun pending-common-type-parameter (expression)
  (when (eq (first expression) :const)
    (getf (cddr expression) :pending-common-type-parameter)))

(defun set-operation-collation-input (target)
  "Use the column collation where a VALUES node already merged its rows."
  (let ((oid (getf target :collation-oid)))
    (if oid
        (list :col 0 :type (getf target :type) :collation-oid oid :explicit-collation-p nil)
        (getf target :expr))))

(defun sql-set-operation-name (operation)
  (case operation
    ((:intersect :intersect-all) "INTERSECT")
    ((:except :except-all) "EXCEPT")
    (otherwise "UNION")))

(defun analyze-union-targets (left right &optional set-operation)
  (unless (= (length left) (length right))
    (ereport "42601" "each ~a query must have the same number of columns"
             (sql-set-operation-name set-operation)))
  (let ((targets nil) (left-input nil) (right-input nil))
    (loop for ltarget in left for rtarget in right for slot from 1
          do (multiple-value-bind (type typmod) (union-common-type ltarget rtarget (sql-set-operation-name set-operation))
               (dolist (target (list ltarget rtarget))
                 (let ((parameter (pending-common-type-parameter (getf target :expr))))
                   (when parameter
                     (setf (getf target :expr) (resolve-deferred-query-parameter parameter type nil)
                           (getf target :type) type
                           (getf target :typmod) -1))))
               (let ((output (list :col slot :type type :typmod typmod))
                     (left-coercion (union-input-expression ltarget slot type typmod))
                     (right-coercion (union-input-expression rtarget slot type typmod)))
                 (when (and set-operation (plusp (sql-type-collation-oid type)))
                   (let* ((inputs
                            (loop for target in (list ltarget rtarget)
                                  for coercion in (list left-coercion right-coercion)
                                  for expression = (set-operation-collation-input target)
                                  collect (cond
                                            ((and (in-unknown-constant-p expression)
                                                  (not (nth-value 1 (expr-collation expression))))
                                             coercion)
                                            ;; A type-changing coercion of an uncollated Var
                                            ;; contributes the result type's default collation.
                                            ((and (not (eq (expr-type expression) type))
                                                  (member (first expression) '(:col :outer-ref))
                                                  (zerop (expr-collation expression)))
                                             coercion)
                                            (t expression))))
                          ;; A projected column with no collation contributes no
                          ;; preference. A conflict formed in this query still does.
                          (oid (merge-expression-collations inputs)))
                     (when (and (eql oid 0) (not (eq set-operation :union-all)))
                       (ereport "42P21" "could not determine common collation for ~a"
                                (sql-set-operation-name set-operation)))
                     (annotate-expression-collation output (or oid 0) nil)))
                 (push (list :name (getf ltarget :name) :type type :typmod typmod
                             :table-oid 0 :attnum 0 :expr output)
                       targets)
                 (push left-coercion left-input)
                 (push right-coercion right-input))))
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
           (ereport "0A000" "invalid UNION/INTERSECT/EXCEPT ORDER BY clause"
                    :detail "Only result column names can be used, not expressions or functions."
                    :hint "Add the expression/function to every SELECT, or move the UNION into a FROM clause.")))
       (require-sql-ordering-operator (getf (nth position targets) :type))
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

(defun projected-target-ref (target position)
  "Reference one projected output slot with the target's SQL type metadata."
  (annotate-expression-collation
   (list :col position :type (getf target :type) :typmod (getf target :typmod))
   (expr-collation (getf target :expr)) nil))

(defun project-distinct-order (order targets)
  "Require selected ORDER BY expressions and use their output slots after grouping."
  (loop for (expression . direction) in order
        for position = (or (position expression targets :key (lambda (target) (getf target :expr)))
                           (position expression targets :key (lambda (target) (getf target :expr))
                                                        :test #'selected-expression-equal-p))
        unless position
          do (ereport "42P10" "for SELECT DISTINCT, ORDER BY expressions must appear in select list")
        collect (cons (projected-target-ref (nth position targets) (1+ position)) direction)))

;;; ---- evaluation ----
