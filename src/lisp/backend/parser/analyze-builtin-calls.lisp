;;;; Type-check builtin arguments and implement native call policies.

(in-package #:pg)

(defun resolve-scalar-builtin (name candidates arguments)
  "Resolve viable native signatures using the shared callable ranking."
  (let ((viable (if (rest candidates)
                    (remove-if-not (lambda (candidate) (scalar-builtin-match-p candidate arguments))
                                   candidates)
                    (and candidates (scalar-builtin-match-p (first candidates) arguments) candidates))))
    (select-ranked-callable
     name (rank-routine-input-candidates viable arguments #'scalar-builtin-argument-types #'scalar-builtin-p)
     arguments)))

(defun coerce-scalar-builtin-argument (argument type)
  "Coerce a resolved input, retaining the concrete type for polymorphic arrays."
  (cond
    ((eq type :anyelement) (check-json-conversion-input argument))
    ((eq type :anyarray)
     ;; Scalar decorations are rejected after lookup and before polymorphic resolution.
     (when (and (in-unknown-constant-p argument) (not *defer-function-constant-coercion-p*))
       (ereport "42804" "could not determine polymorphic type because input has type unknown"))
     argument)
    ((and (eq type :oid) (member (expr-type argument) '(:int2 :int4 :int8)))
     (coerce-numeric-expression-to-oid argument))
    (t (coerce-common-expression argument type))))

(defun coerce-array-comparison-inputs (arguments)
  "Coerce unknowns to the concrete argument type, retaining catalog vector bounds."
  (if *defer-function-constant-coercion-p*
      arguments
      (let ((type (array-comparison-input-type arguments)))
        (mapcar (lambda (argument)
                  (catalog-vector-as-array (coerce-in-constant argument type)))
                arguments))))

(defun coerce-array-search-inputs (name arguments)
  (destructuring-bind (array needle &optional last-argument) arguments
    (destructuring-bind (array-type element-type &optional last-type) (array-search-input-types name arguments)
      (list* (coerce-common-expression (catalog-vector-as-array array) array-type)
             (coerce-common-expression needle element-type)
             (when last-argument
               (list (if (string= name "array_replace")
                         (coerce-common-expression last-argument element-type)
                         (coerce-scalar-builtin-argument last-argument last-type))))))))

(defun analyze-scalar-builtin (name candidates arguments decorated-p &optional raw-call)
  "Resolve a scalar signature and apply its constant coercion policy."
  (when (and (scalar-builtin-iterator (first candidates))
             (atom (scalar-builtin-result-type (first candidates)))
             (or (not *select-set-functions-allowed-p*) *inside-aggregate-input-p*
                 (some #'analyzed-expression-contains-set-p arguments)))
    (ereport "0A000" "~a"
             (if *analyzing-call-arguments-p*
                 "set-returning functions are not allowed in CALL arguments"
                 "set-returning functions are not allowed in this context")))
  (let* ((builtin (resolve-scalar-builtin name candidates arguments))
         (name (or (scalar-builtin-name builtin) name))
         (*defer-function-constant-coercion-p*
           (ecase (scalar-builtin-defer-decorated-coercion-p builtin)
             ((t) decorated-p)
             ((nil) *defer-function-constant-coercion-p*))))
    (let ((inputs
            (case (scalar-builtin-implicit-arguments-p builtin)
              ((:admin :identity) arguments)
              (:array-comparison (coerce-array-comparison-inputs arguments))
              (:array-search (coerce-array-search-inputs name arguments))
              (:sequence (coerce-sequence-builtin-arguments arguments
                                                            (scalar-builtin-argument-types builtin)))
              (otherwise
               (mapcar #'coerce-scalar-builtin-argument arguments
                       (scalar-builtin-argument-types builtin)))))
          (result (scalar-builtin-result-type builtin))
          (signature (scalar-builtin-canonical-signature builtin)))
      ;; pg_trgm uses database character classification even when its
      ;; arguments have implicit collations. Explicit conflicts still fail.
      (when (member (scalar-builtin-evaluator builtin) '(sql-similarity sql-similarity-op))
        (merge-expression-collations arguments))
      (when (scalar-builtin-omitted-defaults builtin)
        (setf inputs (append inputs
                             (mapcar #'analyze-routine-argument-default
                                     (scalar-builtin-omitted-defaults builtin)))))
      (cond
        ((scalar-builtin-iterator builtin)
         (if (consp result)
             (progn (check-record-set-call-context)
                    (make-record-set-call builtin inputs))
             (if (eq result :anyelement)
                 (let ((array (catalog-vector-as-array (first inputs))))
                   (inherit-expression-collation
                    (list :set-func name (list array)
                          :type (sql-array-element-type (expr-type array)) :typmod -1
                          :builtin-argument-types signature)
                    inputs))
                 (inherit-expression-collation
                  (list :set-func name inputs :type result :typmod -1
                                              :builtin-argument-types signature
                                              :fields (scalar-builtin-catalog-output-fields builtin)) inputs))))
        ((eq (scalar-builtin-implicit-arguments-p builtin) :array-comparison)
         (list :func name inputs :type result :typmod -1 :builtin-argument-types signature
                                 :indeterminate-collation-p
                                 (and (not decorated-p)
                                      (eql (scalar-comparison-collation (first arguments) (second arguments) inputs) 0))))
        ((eq (scalar-builtin-implicit-arguments-p builtin) :array-search)
         (let* ((array-result-p (eq result :anycompatiblearray))
                (collation (if (string= name "array_replace")
                               (merge-expression-collations inputs)
                               (scalar-comparison-collation (first arguments) (second arguments) inputs)))
                (node (list :func name inputs :type (if array-result-p (expr-type (first inputs)) result)
                                              :typmod -1 :builtin-argument-types signature
                                              :indeterminate-collation-p (eql collation 0))))
           (if array-result-p (inherit-expression-collation node inputs) node)))
        ;; The short form has no signature slot for binding an alias.
        ((and (eq (scalar-builtin-evaluator builtin) 'sql-array-length)
              (or (null raw-call) (equal (second raw-call) name)))
         (list :array-length (first inputs) (second inputs) :type result :typmod -1))
        ((consp result)
         (list :func name inputs :type :record :typmod -1
                                 :builtin-argument-types signature
                                 :fields (scalar-builtin-record-fields builtin)))
        ((equal (scalar-builtin-evaluator builtin) '(:call eval-sql-regexp-like))
         (list :func name inputs :type result :typmod -1 :builtin-argument-types signature
                                 :indeterminate-collation-p
                                 (and (not (or decorated-p (getf (cdddr raw-call) :call-filter)
                                               (and raw-call (eq raw-call *scalar-call-before-over-check*))))
                                      (eql (merge-expression-collations inputs) 0))))
        ((member (scalar-builtin-evaluator builtin)
                 '((:call eval-sql-regex-substring) sql-similar-substring
                   (:call eval-sql-text-position) (:call eval-sql-starts-with))
                 :test #'equal)
         ;; Preserve the chosen SUBSTRING overload and record input collation
         ;; conflicts for the searches that check them at execution.
         (inherit-expression-collation
          (list :func name inputs :type result :typmod -1
                                  :builtin-argument-types signature
                                  :indeterminate-collation-p
                                  (and (member (scalar-builtin-evaluator builtin)
                                               '((:call eval-sql-regex-substring) (:call eval-sql-text-position)
                                                 (:call eval-sql-starts-with))
                                               :test #'equal)
                                       (eql (scalar-comparison-collation
                                             (first arguments) (second arguments) inputs) 0)))
          inputs))
        (t (inherit-expression-collation
            (list :func name inputs :type result :typmod -1
                                    :builtin-argument-types signature)
            inputs))))))

(defun check-json-conversion-input (argument)
  "Keep the concrete SQL type for polymorphic JSON conversion."
  (let* ((type (expr-type argument))
         (element-type (or (sql-array-element-type type) type)))
    (unless *defer-function-constant-coercion-p*
      (when (in-unknown-constant-p argument)
        (ereport "42804" "could not determine polymorphic type because input has type unknown"))
      (unless (member element-type '(:record :text :varchar :name :bool :int2 :int4 :int8
                                     :numeric :float4 :float8 :json :jsonb :bytea :oid :oid8 :xid :char :bit :date
                                     :time :timetz :timestamp :timestamptz :interval :pg-lsn :inet :int2vector))
        (ereport "0A000" "to_jsonb for type ~a is not supported" type))))
  argument)

(defun analyze-minmax-function (name inputs scope)
  "Choose a common, orderable type for GREATEST and LEAST, including bare parameters."
  (let* ((context (string-upcase name))
         (arguments (mapcar (lambda (input) (analyze-common-type-input input scope t))
                            inputs)))
    (multiple-value-bind (coerced type)
        (coerce-common-type-inputs inputs arguments scope context)
      (when (analyzed-expression-contains-set-p arguments)
        (ereport "0A000" "set-returning functions are not allowed in ~a" context))
      (when (member type '(:json :json-array))
        (json-equality-or-order-error type t))
      (inherit-expression-collation
       (list :func name coerced :type type :typmod (common-expression-typmod coerced))
       coerced))))

(defun scalar-builtin-record-fields (builtin)
  "Resolve a record field binding at use time so reloads see the current fields."
  (when builtin
    (let ((result (scalar-builtin-result-type builtin)))
      (when (and (consp result) (eq (car result) :record))
        (symbol-value (cdr result))))))

(defun check-record-set-call-context ()
  (unless *select-set-functions-allowed-p*
    (ereport "0A000" "~a"
             (if *analyzing-call-arguments-p*
                 "set-returning functions are not allowed in CALL arguments"
                 "set-returning functions are not allowed in this context")))
  (when *inside-aggregate-input-p*
    (ereport "0A000" "aggregate function calls cannot contain set-returning functions")))

(defun make-record-set-call (builtin arguments)
  (list :set-func (scalar-builtin-name builtin) arguments :type :record :typmod -1
                                                          :builtin-argument-types (scalar-builtin-canonical-signature builtin)
                                                          :fields (scalar-builtin-record-fields builtin)))

(defun resolve-random-call-overload (name arguments schema signature candidates)
  "Select a random or setseed overload using the uncoerced call signature."
  (handler-case
      (resolve-scalar-builtin name candidates arguments)
    (pg-error (condition)
      (let ((state (pg-error-sqlstate condition)))
        (unless (member state '("42883" "42725") :test #'equal)
          (error condition))
        (report-numeric-function-resolution-error
         name arguments :schema schema :signature signature
         :ambiguous-p (equal state "42725"))))))

(defun resolve-random-call-parameters (name arguments parameters scope schema signature candidates)
  "Select the numeric overload before typing deferred random bounds or a seed."
  (let ((selected (resolve-random-call-overload name arguments schema signature candidates)))
    (loop for argument in arguments for parameter in parameters
          for type in (scalar-builtin-argument-types selected)
          collect (if parameter
                      (resolve-deferred-query-parameter parameter type scope)
                      argument))))

(defun report-named-variadic-placement (name &optional signature procedure-p)
  "Report that the selected overload maps the decorated argument to an earlier slot."
  (ereport "42883" "~a"
           (if signature
               (format nil "~:[function~;procedure~] ~a(~a) does not exist" procedure-p name signature)
               (format nil "function ~a with these arguments does not exist" name))
           :hint "The VARIADIC parameter must be placed last, even when using argument names."))

(defun analyze-random-arguments (arguments table name schema variadic candidates)
  "Analyze random/setseed arguments in caller order, then bind random's min/max.
Return the original signature separately so resolution errors retain argument
names and unknown types.  setseed has no catalog argument names."
  (let* ((unresolved nil)
         (analyzed
           (loop for argument in arguments for index from 0
                 for input = (if (eq (first argument) :named-arg) (third argument) argument)
                 collect (or (analyze-common-type-input input table t)
                             (progn
                               (push (cons index input) unresolved)
                               (list :const +null+ :type :text)))))
         (argument-names nil) (names nil)
         (slots (make-array 2 :initial-element nil))
         (parameter-slots (when unresolved (make-array 2 :initial-element nil)))
         (position 0) (invalid nil) (overlapping nil) (misplaced-variadic-p nil))
    ;; transformFuncCall transforms every argument before ParseFuncOrColumn
    ;; checks named notation; an invalid expression takes precedence.
    (loop for argument in arguments
          for value in analyzed
          for input-index from 0
          do (let* ((named (eq (first argument) :named-arg))
                    (arg-name (and named (second argument)))
                    (index (if named (position arg-name '("min" "max") :test #'equal)
                               (prog1 position (incf position)))))
               (when (and (not named) names)
                 (ereport "42601" "positional argument cannot follow named argument"))
               (when (and named (member arg-name names :test #'equal))
                 (ereport "42601" "argument name ~s used more than once" arg-name))
               (when (and named index (< index position)) (setf overlapping t))
               (when (and variadic named index (= input-index (1- (length arguments)))
                          (/= index input-index))
                 (setf misplaced-variadic-p t))
               (when named (push arg-name names))
               (push arg-name argument-names)
               (if (and index (< index 2) (not (aref slots index)))
                   (progn
                     (setf (aref slots index) value)
                     (when parameter-slots
                       (setf (aref parameter-slots index) (cdr (assoc input-index unresolved)))))
                   (setf invalid t))))
    (let ((signature (call-signature analyzed (nreverse argument-names))))
      (when (and names
                 (or (every (lambda (item) (equal (scalar-builtin-name item) "setseed")) candidates)
                     invalid
                     (not (every #'identity slots))))
        (report-numeric-function-resolution-error
         name analyzed :schema schema :signature signature :named-p t :overlapping-p overlapping))
      (let ((ordered (if names (coerce slots 'list) analyzed)))
        (when misplaced-variadic-p
          (resolve-random-call-overload name ordered schema signature candidates)
          (report-named-variadic-placement
           (if schema (format nil "~a.~a" schema name) name) signature))
        (when unresolved
          (let ((parameters (if names (coerce parameter-slots 'list)
                                (loop for index below (length ordered)
                                      collect (cdr (assoc index unresolved))))))
            (setf ordered (resolve-random-call-parameters name ordered parameters table schema signature candidates))))
        (values ordered signature)))))

(defun scalar-builtin-call-policy-p (candidates policies)
  (some (lambda (builtin) (member (scalar-builtin-implicit-arguments-p builtin) policies))
        candidates))

(defun numeric-function-p (name &optional (candidates (gethash name *scalar-builtin-descriptors*)))
  "Recognize registered math calls that use the numeric diagnostic path."
  (scalar-builtin-call-policy-p candidates '(:numeric :random)))

(defun numeric-function-argument-count-p (name count)
  "Match the supported numeric pg_proc overloads before checking argument names."
  (some (lambda (builtin) (= count (length (scalar-builtin-argument-types builtin))))
        (gethash name *scalar-builtin-descriptors*)))

(defun report-numeric-function-resolution-error
    (name args &key schema signature ambiguous-p named-p overlapping-p)
  "Report supported numeric lookup failures using the caller's uncoerced types.
Like ParseFuncOrColumn, distinguish ambiguous candidates from missing functions;
for missing functions, count takes precedence over overlapping or unknown names,
then argument types. Only ambiguity and type failures carry the cast hint."
  (let ((wrong-count (not (numeric-function-argument-count-p name (length args)))))
    (ereport (if ambiguous-p "42725" "42883") "function ~a(~a) ~a"
             (if schema (format nil "~a.~a" schema name) name)
             (or signature (call-signature args))
             (if ambiguous-p "is not unique" "does not exist")
             :detail (cond (ambiguous-p "Could not choose a best candidate function.")
                           (wrong-count "No function of that name accepts the given number of arguments.")
                           (overlapping-p "In the closest available match, an argument was specified both positionally and by name.")
                           (named-p "No function of that name accepts the given argument names.")
                           (t "No function of that name accepts the given argument types."))
             :hint (when (or ambiguous-p (and (not wrong-count) (not named-p) (not overlapping-p)))
                     "You might need to add explicit type casts."))))

(defun analyze-numeric-call-arguments (name arguments table &optional schema)
  "Match ParseFuncOrColumn's errors for numeric calls using named notation."
  (let ((analyzed (mapcar (lambda (argument)
                            (analyze-expr (if (eq (first argument) :named-arg)
                                              (third argument) argument) table))
                          arguments))
        (names nil)
        (argument-names nil))
    ;; transformFuncCall analyzes all arguments before checking named notation.
    ;; These numeric pg_proc entries have no proargnames, so no named call binds.
    (dolist (argument arguments)
      (let ((arg-name (and (eq (first argument) :named-arg) (second argument))))
        (when (and (null arg-name) names)
          (ereport "42601" "positional argument cannot follow named argument"))
        (when (and arg-name (member arg-name names :test #'equal))
          (ereport "42601" "argument name \"~a\" used more than once" arg-name))
        (when arg-name (push arg-name names))
        (push arg-name argument-names)))
    ;; Lookup rejects these names regardless of types; arity determines which
    ;; ParseFuncOrColumn detail is reported, using the uncoerced signature.
    (report-numeric-function-resolution-error
     name analyzed :schema schema :named-p t
     :signature (call-signature analyzed (nreverse argument-names)))))

(defun native-catalog-named-signature (builtin)
  "Expose catalogued input names and defaults to named argument resolution."
  (let* ((name (scalar-builtin-name builtin))
         (types (scalar-builtin-argument-types builtin))
         (entry (native-procedure-entry name types)))
    (loop for parameter in (sixth entry)
          for type in types
          for index from 0
          for default = (nth index (tenth entry))
          collect (list parameter type
                        (if default
                            (ecase (first default)
                              ((:bool :const) (second default))
                              (:bound-default (second (second default))))
                            :required)))))

(defun analyze-catalog-call-inputs (arguments table &key signature defer-untyped-p before-named-validation)
  "Analyze catalog arguments in caller order and validate named argument syntax.
When deferring untyped parameters, also return their raw forms by input position.
BEFORE-NAMED-VALIDATION lets aggregate FILTER follow its operands and precede lookup."
  (let* ((unresolved nil)
         (analyzed
           (loop for raw in arguments for position from 0
                 for named = (eq (first raw) :named-arg)
                 for input = (if named (third raw) raw)
                 for index = (catalog-call-argument-index raw position signature)
                 collect (progn
                           (when index
                             (infer-query-parameter-type input (second (nth index signature))))
                           (let ((untyped-p (and defer-untyped-p (untyped-query-parameter-occurrence-p input))))
                             (when defer-untyped-p (push (and untyped-p input) unresolved))
                             (if untyped-p
                                 (progn (resolve-deferred-parameter-collation input)
                                        (list :const +null+ :type :text))
                                 (analyze-expr input table))))))
         (names nil))
    (when before-named-validation (funcall before-named-validation))
    (dolist (raw arguments)
      (let ((name (and (eq (first raw) :named-arg) (second raw))))
        (when (and (null name) names)
          (ereport "42601" "positional argument cannot follow named argument"))
        (when (and name (member name names :test #'equal))
          (ereport "42601" "argument name ~s used more than once" name))
        (when name (push name names))))
    (values analyzed names (nreverse unresolved))))

(defun analyze-named-builtin-arguments (name arguments table variadic signature)
  "Bind supplied arguments and defaults using the catalog parameter order."
  (multiple-value-bind (analyzed names) (analyze-catalog-call-inputs arguments table :signature signature)
    (let* ((assigned (make-array (length signature) :initial-element nil))
           (slots (make-array (length signature) :initial-element nil))
           (bindings nil))
      (loop for raw in arguments for expression in analyzed
            for position from 0
            for index = (catalog-call-argument-index raw position signature)
            for type = (and index (< index (length signature)) (second (nth index signature)))
            do (unless (and type (not (aref assigned index))
                            (or (in-unknown-constant-p expression)
                                (sql-implicit-coercion-p (expr-type expression) type)))
                 (ereport "42883" "function ~a with these arguments does not exist" name))
               (setf (aref assigned index) t)
               (push (list index expression type) bindings))
      (when (and variadic names (/= (caar bindings) (1- (length arguments))))
        (report-named-variadic-placement name))
      (loop for (parameter type default) in signature for index from 0
            unless (aref assigned index)
              do (when (eq default :required)
                   (ereport "42883" "function ~a(~a) does not exist" name (call-signature analyzed)))
                 (setf (aref slots index) (list :const default :type type :typmod -1)))
      (dolist (binding (nreverse bindings))
        (destructuring-bind (index expression type) binding
          (setf (aref slots index) (coerce-common-expression expression type))))
      (coerce slots 'list))))

(defun analyze-call-argument-list (name arguments table &optional variadic schema
                                                          (candidates (gethash name *scalar-builtin-descriptors*)))
  "Analyze call arguments, binding supported named arguments."
  (let ((parameters (or (scalar-builtin-named-parameters candidates)
                        (when (and (not (scalar-builtin-call-policy-p candidates '(:random)))
                                   (some (lambda (arg) (eq (first arg) :named-arg)) arguments))
                          (loop for builtin in candidates
                                for signature = (native-catalog-named-signature builtin)
                                when (and signature
                                          (<= (count :required signature :key #'third)
                                              (length arguments) (length signature))
                                          (every (lambda (argument)
                                                   (or (not (eq (first argument) :named-arg))
                                                       (catalog-call-argument-index argument nil signature)))
                                                 arguments))
                                  return signature)))))
    (cond (parameters
           (analyze-named-builtin-arguments name arguments table variadic parameters))
          ((scalar-builtin-call-policy-p candidates '(:catalog-nullary))
           (analyze-catalog-call-inputs arguments table))
          ((scalar-builtin-call-policy-p candidates '(:format))
           (loop for input in arguments
                 for position from 0
                 collect (cond ((eq (first input) :named-arg)
                                (ereport "42883" "function ~a with named arguments does not exist" name))
                               ((and (zerop position) (untyped-query-parameter-p input))
                                (resolve-deferred-query-parameter input :text table))
                               ((and variadic (untyped-query-parameter-occurrence-p input))
                                (list :const +null+ :type :text))
                               (t (analyze-expr input table)))))
          ((scalar-builtin-call-policy-p candidates '(:random))
           (analyze-random-arguments arguments table name schema variadic candidates))
          ((and (numeric-function-p name candidates)
                (some (lambda (argument) (eq (first argument) :named-arg)) arguments))
           (analyze-numeric-call-arguments name arguments table schema))
          ((some (lambda (argument) (eq (first argument) :named-arg)) arguments)
           (analyze-catalog-call-inputs arguments table :defer-untyped-p t)
           (ereport "42883" "function ~a with named arguments does not exist" name))
          ((or (null candidates)
               (and variadic (some #'scalar-builtin-variadic-analyzer candidates)))
           (analyze-catalog-call-inputs arguments table :defer-untyped-p t))
          (t (mapcar (lambda (argument) (analyze-expr argument table)) arguments)))))

(defun analyze-numeric-overload (name candidates args first-type)
  "Use the preferred numeric domain when it remains visible in the selected namespace."
  (flet ((preferred-p (builtin)
           (eq first-type (first (scalar-builtin-argument-types builtin)))))
    (let ((preferred (remove-if-not #'preferred-p candidates)))
      (analyze-scalar-builtin
       name
       (if (and (null preferred) candidates (native-call-namespace-overrides-p)
                (some #'preferred-p (gethash name *scalar-builtin-descriptors*)))
           candidates
           preferred)
       args *defer-function-constant-coercion-p*))))

(defun analyze-basic-numeric-function (name args &optional (candidates (gethash name *scalar-builtin-descriptors*)))
  "Choose the preferred numeric domain before checking the catalog signature."
  (let* ((argument (first args))
         (unknown-p (in-unknown-constant-p argument))
         (type (expr-type argument)))
    (check-trunc-overload-ambiguity name args)
    (analyze-numeric-overload name candidates args
                              (cond ((= (length args) 2) :numeric)
                                    ((and (not unknown-p)
                                          (or (string= name "abs") (eq type :numeric)))
                                     type)
                                    (t :float8)))))

(defun preferred-numeric-input-type (args)
  "Prefer float8 unless a known numeric argument can keep all inputs in numeric."
  (if (and (some (lambda (arg) (and (not (in-unknown-constant-p arg))
                                    (eq (expr-type arg) :numeric))) args)
           (notany (lambda (arg) (member (expr-type arg) '(:float4 :float8))) args))
      :numeric :float8))

(defun analyze-power-function (name args &optional (candidates (gethash name *scalar-builtin-descriptors*)))
  "Resolve power operands using the preferred domain and the registry signature."
  (analyze-numeric-overload name candidates args (preferred-numeric-input-type args)))

(defun analyze-width-bucket (args candidates)
  "Resolve compatible thresholds or select the catalog's preferred range signature."
  (case (length args)
    (2
     (let* ((builtin (find :anycompatible candidates
                           :key (lambda (item) (first (scalar-builtin-argument-types item)))))
            (signature (scalar-builtin-argument-types builtin))
            (type (width-bucket-threshold-type args))
            (inputs (if *defer-function-constant-coercion-p*
                        args
                        (let ((array-type (width-bucket-threshold-array-type type))
                              (array (second args)))
                          (list (coerce-common-expression (first args) type)
                                (if (eq (expr-type array) :int2vector)
                                    (list :cast array :type array-type :typmod -1)
                                    (coerce-common-expression array array-type)))))))
       (list :func "width_bucket" inputs :type (scalar-builtin-result-type builtin) :typmod -1
                                         :builtin-argument-types signature)))
    (4
     (analyze-numeric-overload "width_bucket" candidates args
                               (preferred-numeric-input-type (subseq args 0 3))))
    (otherwise (ereport "42883" "function width_bucket(~a) does not exist" (call-signature args)))))

(defun analyze-numeric-function (name candidates args schema &optional signature)
  "Resolve a numeric catalog call, retaining its original diagnostic signature.
Argument transformation and named-notation validation happen before this call,
so a nested argument error keeps its own diagnostics."
  (handler-case
      (let* ((canonical-name (scalar-builtin-name (first candidates)))
             (implementation (when (every (lambda (item)
                                            (equal canonical-name (scalar-builtin-name item)))
                                          candidates)
                               canonical-name)))
        (cond
          ((equal implementation "width_bucket")
           (analyze-width-bucket args candidates))
          ((member implementation '("abs" "sign" "round" "trunc" "ceil" "ceiling" "floor"
                                    "sqrt" "exp" "ln" "log" "log10")
                   :test #'equal)
           (analyze-basic-numeric-function implementation args candidates))
          ((member implementation '("power" "pow") :test #'equal)
           (analyze-power-function implementation args candidates))
          (t (analyze-scalar-builtin name candidates args *defer-function-constant-coercion-p*))))
    (pg-error (condition)
      (if (member (pg-error-sqlstate condition) '("42883" "42725") :test #'string=)
          (report-numeric-function-resolution-error
           name args :schema schema :signature signature
                     :ambiguous-p (string= (pg-error-sqlstate condition) "42725"))
          (error condition)))))

(defun report-qualified-routine-lookup-failure (name schema arguments table order analyzed-arguments)
  "Report a qualified lookup failure using the types seen before FILTER."
  (let* ((args (or analyzed-arguments
                   (analyze-catalog-call-inputs arguments table :defer-untyped-p t)))
         (names (mapcar (lambda (argument)
                          (when (eq (first argument) :named-arg)
                            (second argument)))
                        arguments))
         (misplaced-order-p (> (length order) 1)))
    (unless (sql-namespace-oid schema)
      (ereport "3F000" "schema ~s does not exist" schema))
    (ereport "42883" "function ~a.~a(~a) does not exist"
             schema name (call-signature args names)
             :detail (when misplaced-order-p
                       "No aggregate function matches the given name and argument types.")
             :hint (when misplaced-order-p
                     "Perhaps you misplaced ORDER BY; ORDER BY must appear after all regular arguments of the aggregate."))))

(defun record-view-regclass-literal (syntax name sequence relation &optional numeric-oid)
  (when syntax
    (when (and (typep relation 'pg-index) (not (pg-index-logical-visible-p relation)))
      (ereport "42P01" "index \"~a\" is not available" name))
    (setf (gethash syntax *view-literal-bindings*)
          (cond (sequence (list :view-bound-sequence (pg-sequence-name sequence)
                                (pg-sequence-oid sequence) numeric-oid))
                (relation (list :view-bound-nonsequence name
                                (etypecase relation
                                  (pg-class (pg-class-oid relation))
                                  (pg-index (pg-index-oid relation)))
                                numeric-oid))
                (t (list :view-unresolved-regclass name numeric-oid))))))

(defun coerce-sequence-builtin-arguments (arguments types)
  "Resolve unknown sequence inputs as regclass and retain view dependencies."
  (let ((argument (first arguments)))
    (when (and *view-literal-bindings* (not *defer-function-constant-coercion-p*)
               (in-unknown-constant-p argument) (stringp (second argument)))
      (let ((literal (second argument))
            (syntax (and *view-literal-bindings* (view-constant-source argument))))
        (cond ((string= literal "-")
               (record-view-regclass-literal syntax literal nil nil 0))
              ((and (plusp (length literal))
                    (every (lambda (character) (char<= #\0 character #\9)) literal))
               (let ((oid (sql-oid-input literal)))
                 (when syntax
                   (record-view-regclass-literal
                    syntax literal
                    (loop for sequence being the hash-values of (catalog-visible-sequences (current-database))
                          when (eql oid (pg-sequence-oid sequence)) return sequence)
                    (or (find-table-by-oid oid) (find-index-by-oid oid)
                        (lookup-sql-system-relation oid))
                    oid))))
              (t
               (multiple-value-bind (name sequence relation) (check-sequence-function-relation literal)
                 (record-view-regclass-literal syntax name sequence relation))))))
    (cons (if (and (eq (first types) :regclass)
                   (not *defer-function-constant-coercion-p*))
              (coerce-in-constant argument :regclass)
              argument)
          (mapcar #'coerce-common-expression (rest arguments) (rest types)))))

(defun check-sequence-function-relation (name &optional require-sequence-p)
  "Resolve a sequence call's relation without relocking an analysis caller.

Unknown literals name any relation, like regclassin.  Check the sequence kind
only when a non-NULL call executes; explicit text arguments arrive here then."
  (with-write-lock-if-needed
    (let ((sequence (lookup-sequence name))
          (relation (or (lookup-table name) (lookup-index name))))
      (unless (or sequence relation)
        (ereport "42P01" "relation \"~a\" does not exist" name))
      (when (and require-sequence-p (not sequence))
        (ereport "42809" "\"~a\" is not a sequence" name))
      (values name sequence relation))))

(defun analyze-variadic-any-call (name candidates args variadic)
  "Resolve a variadic-any native call while retaining the caller's argument types."
  (let ((arity (length args)))
    (when (> arity 100)
      (ereport "54023" "cannot pass more than 100 arguments to a function"))
    (when variadic
      (unless (= arity 1)
        (ereport "42883" "function ~a(~a) does not exist" name (call-signature args)))
      (let ((type (expr-type (first args))))
        (unless (sql-array-argument-element-type type)
          (ereport "42804" "VARIADIC argument must be an array"))))
    (let ((builtin (scalar-builtin-for-evaluation candidates arity (first args))))
      (list :func name args :type (scalar-builtin-result-type builtin) :typmod -1
                            :variadic variadic
                            :builtin-argument-types (scalar-builtin-argument-types builtin)))))

(defun analyze-format-call (name candidates arguments variadic)
  "Coerce the leading text argument and preserve the output types of variadic values."
  (let* ((control (first arguments))
         (candidate (and control
                         (scalar-builtin-for-evaluation candidates (length arguments) control)))
         (packed-p (and variadic candidate
                        (eq (car (last (scalar-builtin-argument-types candidate))) :variadic-any))))
    (unless (and candidate
                 (or (in-unknown-constant-p control)
                     (sql-implicit-coercion-p (expr-type control) :text))
                 (or (not packed-p) (= (length arguments) 2)))
      (ereport "42883" "function ~a(~a) does not exist" name (call-signature arguments)))
    (when (> (length arguments) 100)
      (ereport "54023" "cannot pass more than 100 arguments to a function"))
    (when packed-p
      (let ((type (expr-type (second arguments))))
        (unless (sql-array-argument-element-type type)
          (ereport "42804" "VARIADIC argument must be an array"))))
    (let ((inputs (cons (coerce-scalar-builtin-argument control :text) (rest arguments))))
      (inherit-expression-collation
       (list :func name inputs :type :text :typmod -1 :variadic packed-p
                               :builtin-argument-types (scalar-builtin-argument-types candidate))
       inputs))))

(defun analyze-concat-call (name candidates arguments variadic)
  "Resolve CONCAT through the variadic-any registry and derive its text collation."
  (unless arguments
    (ereport "42883" "function ~a() does not exist" name))
  (inherit-expression-collation (analyze-variadic-any-call name candidates arguments variadic) arguments))
