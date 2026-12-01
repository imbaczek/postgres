;;;; analyze-builtin-calls.lisp -- Scalar builtin execution, overload resolution, and call analysis.

(in-package #:pg)

(defun scalar-builtin-iterator (builtin)
  (when builtin
    (let ((evaluator (scalar-builtin-evaluator builtin)))
      (when (and (consp evaluator) (eq (car evaluator) :iterator))
        (second evaluator)))))

(defun eval-scalar-builtin (builtin arguments first-argument call)
  (if (and (scalar-builtin-strict-p builtin) (member +null+ arguments))
      +null+
      (let ((evaluator (scalar-builtin-evaluator builtin)))
        (if (consp evaluator)
            (ecase (car evaluator)
              (:typed-first (apply (cdr evaluator) (expr-type first-argument) arguments))
              (:call (funcall (second evaluator) call arguments))
              (:named (apply (second evaluator) arguments)))
            (apply evaluator arguments)))))

(defun scalar-builtin-match-p (builtin arguments)
  (let ((types (scalar-builtin-argument-types builtin))
        (policy (scalar-builtin-implicit-arguments-p builtin)))
    (and (= (length arguments) (length types))
         (loop for argument in arguments for type in types for position from 0
               always (cond ((eq policy :admin) (admin-arg-coercible-p argument type))
                            ((and (eq policy :sequence) (zerop position))
                             (eq (expr-type argument) :text))
                            ((eq policy :identity) (or (eq type :any) (eq (expr-type argument) type)))
                            ((in-unknown-constant-p argument) t)
                            ((eq type :anyelement) t)
                            ((eq type :anyarray)
                             (or (eq (expr-type argument) :int2vector)
                                 (sql-array-element-type (expr-type argument))))
                            (policy (sql-implicit-coercion-p (expr-type argument) type))
                            (t (eq (expr-type argument) type)))))))

(declaim (inline resolve-callable-candidate))

(defun resolve-callable-candidate (name candidates arguments score-candidate)
  "Select the highest-ranked callable. A NIL score means the signature is inapplicable."
  (declare (dynamic-extent score-candidate))
  (let ((best nil) (best-score -1) (tied-p nil))
    (dolist (candidate candidates)
      (let ((score (funcall score-candidate candidate)))
        (when score
          (cond ((or (null best) (> score best-score)) (setf best candidate best-score score tied-p nil))
                ((= score best-score) (setf tied-p t))))))
    (cond ((not best)
           (ereport "42883" "function ~a(~a) does not exist" name (call-signature arguments)))
          (tied-p
           (ereport "42725" "function ~a(~a) is not unique" name (call-signature arguments)))
          (t best))))

(defun resolve-scalar-builtin (name candidates arguments)
  "Rank by exact matches, then prefer text in an unknown first argument.
The supported ambiguous bit and bytea overloads have no text candidate."
  (let ((unknown-first-p (and arguments (in-unknown-constant-p (first arguments)))))
    (resolve-callable-candidate
     name candidates arguments
     (lambda (candidate)
       (when (scalar-builtin-match-p candidate arguments)
         (let* ((types (scalar-builtin-argument-types candidate))
                (exact-count (loop for argument in arguments for type in types
                                   count (and (not (in-unknown-constant-p argument))
                                              (eq (expr-type argument) type)))))
           (+ (* 2 exact-count)
              (if (and unknown-first-p (eq (first types) :text)) 1 0))))))))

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

(defun analyze-scalar-builtin (name candidates arguments decorated-p)
  "Resolve a scalar signature and apply its constant coercion policy.
Use :ALWAYS for signatures whose unknown inputs already used runtime casts."
  (when (and (scalar-builtin-iterator (first candidates))
             (eq (scalar-builtin-result-type (first candidates)) :text)
             (or (not *select-set-functions-allowed-p*) *inside-aggregate-input-p*
                 (some #'analyzed-expression-contains-set-p arguments)))
    (ereport "0A000" "set-returning functions are not allowed in this context"))
  (let* ((builtin (resolve-scalar-builtin name candidates arguments))
         (*defer-function-constant-coercion-p*
           (ecase (scalar-builtin-defer-decorated-coercion-p builtin)
             ((t) decorated-p)
             ((nil) *defer-function-constant-coercion-p*)
             (:always t))))
    (let ((inputs
            (case (scalar-builtin-implicit-arguments-p builtin)
              ((:admin :identity) arguments)
              (:sequence (coerce-sequence-builtin-arguments arguments
                                                            (scalar-builtin-argument-types builtin)))
              (otherwise
               (mapcar #'coerce-scalar-builtin-argument arguments
                       (scalar-builtin-argument-types builtin)))))
          (result (scalar-builtin-result-type builtin)))
      (cond
        ((scalar-builtin-iterator builtin)
         (if (consp result)
             (progn (check-record-set-call-context)
                    (make-record-set-call builtin inputs))
             (list :set-func name inputs :type result :typmod -1)))
        ;; Preserve the allocation-free evaluator and the stored expression shape.
        ((eq (scalar-builtin-evaluator builtin) 'sql-array-length)
         (list :array-length (first inputs) (second inputs) :type result :typmod -1))
        ((consp result)
         (list :func name inputs :type :record :typmod -1 :fields (scalar-builtin-record-fields builtin)))
        (t (list :func name inputs :type result :typmod -1))))))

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

(defun sql-typed-to-json (type value &optional pretty)
  (sql-to-json value type 0 pretty))

(defun sql-typed-to-jsonb (type value)
  (sql-to-jsonb value type))

(defun sql-string-to-array (text separator &optional null-string)
  "Split text at delimiters, replacing fields equal to the optional NULL string.
A NULL delimiter splits at character boundaries; empty input yields an empty array."
  (when (eq text +null+) (return-from sql-string-to-array +null+))
  (let ((elements (make-array 0 :adjustable t :fill-pointer 0)))
    (labels ((emit (field)
               (check-for-interrupts)
               (when (>= (length elements) +max-varlena-array-elements+)
                 (ereport "54000" "array size exceeds the maximum allowed"))
               (vector-push-extend
                (if (and null-string (not (eq null-string +null+))
                         (string= field null-string))
                    +null+ field)
                elements)))
      (cond
        ((zerop (length text)) nil)
        ((eq separator +null+)
         (loop for character across text do (emit (string character))))
        ((zerop (length separator)) (emit text))
        (t
         (loop with start = 0
               for end = (search separator text :start2 start)
               do (emit (subseq text start end))
               while end
               do (setf start (+ end (length separator))))))
      (let ((size (length elements)))
        (make-sql-array :element-type-id :text :elements (coerce elements 'simple-vector)
                        :dimensions (when (plusp size) (list size))
                        :lower-bounds (when (plusp size) '(1)))))))

(defun sql-chr (code)
  (cond ((minusp code) (ereport "22023" "character number must be positive"))
        ((zerop code) (ereport "54000" "null character not permitted"))
        ((> code #x10ffff)
         (ereport "54000" "requested character too large for encoding: ~d" code))
        ((<= #xd800 code #xdfff)
         (ereport "54000" "requested character not valid for encoding: ~d" code))
        (t (string (code-char code)))))

(defun sql-array-to-string (input delimiter &optional replacement)
  "Join unquoted array elements, omitting NULL unless a replacement is supplied."
  (sql-strict-let ((array input) (separator delimiter))
    (let* ((ordinary-array-p (sql-array-p array))
           (elements (if ordinary-array-p (sql-array-elements array) array))
           (element-type (if ordinary-array-p (sql-array-element-type-id array) :int2))
           (printed nil))
      (with-output-to-string (stream)
        (loop for value across elements
              for index from 0
              do (when (zerop (mod index 4096)) (check-for-interrupts))
                 (unless (and (eq value +null+)
                              (or (null replacement) (eq replacement +null+)))
                   (when printed (write-string separator stream))
                   (write-string (if (eq value +null+) replacement
                                     (value->text value element-type))
                                 stream)
                   (setf printed t)))))))

(defun analyze-minmax-function (name arguments)
  "Coerce GREATEST and LEAST inputs to a common, orderable type."
  (let* ((type (common-expression-type arguments (string-upcase name)))
         (coerced (mapcar (lambda (argument) (coerce-common-expression argument type))
                          arguments)))
    (when (analyzed-expression-contains-set-p arguments)
      (ereport "0A000" "set-returning functions are not allowed in ~a" (string-upcase name)))
    (when (member type '(:json :json-array))
      (json-equality-or-order-error type t))
    (list :func name coerced :type type :typmod (common-expression-typmod coerced))))

(defun sql-minmax (better-p arguments)
  "Select an extremum, ignoring NULL unless every input is NULL."
  (let ((result +null+))
    (dolist (value arguments result)
      (unless (eq value +null+)
        (when (or (eq result +null+) (funcall better-p (compare-3way value result)))
          (setf result value))))))

(defun sql-substring-range (start length length-p)
  "Return a zero-based offset and a count, or NIL count for the tail."
  (when (and length-p (minusp length))
    (ereport "22011" "negative substring length not allowed"))
  (let ((adjusted (max 1 start)))
    (values (1- adjusted)
            (unless (or (not length-p) (> (+ start length) +int4-max+))
              (max 0 (- (+ start length) adjusted))))))

(defun sql-substring (value start &optional (length nil length-p))
  "Match text and bytea substring position and length rules."
  (multiple-value-bind (offset count) (sql-substring-range start length length-p)
    (let* ((size (length value))
           (begin (min size offset))
           (end (if count (min size (+ begin count)) size)))
      (subseq value begin end))))

(defvar *toast-slice-current* nil)

(defun eval-toast-substring (arguments context type)
  "Evaluate a selected external bytea or text substring at its projection position."
  (let ((bounds (mapcar (lambda (argument) (eval-expr argument nil)) (rest arguments))))
    (when (member +null+ bounds)
      ;; Full text materialization validated UTF-8 even when a bound was NULL.
      (when (eq type :text)
        (destructuring-bind (toast pointer snapshot environment) context
          (declare (ignore environment))
          (unless toast (ereport "XX001" "external value has no owning TOAST relation"))
          (toast-fetch-text-slice toast pointer snapshot 0 0
                                  :index-reader #'select-toast-index-reader)))
      (return-from eval-toast-substring +null+))
    (when (and (eq type :text) (rest bounds) (minusp (second bounds)))
      ;; Preserve full-materialization error ordering for corrupt text.
      (destructuring-bind (toast pointer snapshot environment) context
        (declare (ignore environment))
        (unless toast (ereport "XX001" "external value has no owning TOAST relation"))
        (toast-fetch-text-slice toast pointer snapshot 0 0
                                :index-reader #'select-toast-index-reader)))
    (multiple-value-bind (offset count)
        (sql-substring-range (first bounds) (second bounds) (not (null (rest bounds))))
      (destructuring-bind (toast pointer snapshot environment) context
        (declare (ignore environment))
        (unless toast (ereport "XX001" "external value has no owning TOAST relation"))
        (if (eq type :bytea)
            (toast-fetch-value-slice toast pointer snapshot offset (or count #x40000000)
                                     :index-reader #'select-toast-index-reader)
            (toast-fetch-text-slice toast pointer snapshot offset count
                                    :index-reader #'select-toast-index-reader))))))

(defun toast-length-mode (expression)
  "Identify the TOAST length operation shared by projection planning and evaluation."
  (let ((name (second expression))
        (arguments (third expression)))
    (when (and arguments (null (rest arguments)))
      (let ((type (expr-type (first arguments))))
        (cond
          ((string= name "octet_length")
           (when (member type '(:text :varchar :bytea)) :octets))
          ((eq type :bytea)
           (when (string= name "length") :octets))
          ((and (member type '(:text :varchar))
                (member name '("length" "char_length" "character_length") :test #'string=))
           :characters))))))

(defun eval-toast-length (mode context)
  "Evaluate a direct external length projection without materializing the value."
  (destructuring-bind (toast pointer snapshot environment) context
    (declare (ignore environment))
    (unless toast (ereport "XX001" "external value has no owning TOAST relation"))
    (ecase mode
      (:octets (toast-raw-value-size toast pointer snapshot))
      (:characters (toast-map-text-characters toast pointer snapshot nil
                                              :index-reader #'select-toast-index-reader)))))

(defun scalar-builtin-record-fields (builtin)
  "Resolve a record field binding at use time so reloads see the current fields."
  (when builtin
    (let ((result (scalar-builtin-result-type builtin)))
      (when (and (consp result) (eq (car result) :record))
        (symbol-value (cdr result))))))

(defun check-record-set-call-context ()
  (unless *select-set-functions-allowed-p*
    (ereport "0A000" "set-returning functions are not allowed in this context"))
  (when *inside-aggregate-input-p*
    (ereport "0A000" "aggregate function calls cannot contain set-returning functions")))

(defun make-record-set-call (builtin arguments)
  (list :set-func (scalar-builtin-name builtin) arguments :type :record :typmod -1
                                                          :fields (scalar-builtin-record-fields builtin)))

(defun random-call-signature (arguments &optional names)
  "Describe the caller's argument types before overload coercion.
Unknown literals retain PostgreSQL's unknown type in random/setseed errors;
NAMES keeps named notation in its original order, before min/max reordering."
  (format nil "~{~a~^, ~}"
          (loop for argument in arguments
                for index from 0
                for name = (nth index names)
                for type = (if (in-unknown-constant-p argument)
                               "unknown" (typed-arg-name argument))
                collect (if name (format nil "~a => ~a" name type) type))))

(defun analyze-random-arguments (arguments table &optional (name "random") schema)
  "Analyze random/setseed arguments in caller order, then bind random's min/max.
Return the original signature separately so resolution errors retain argument
names and unknown types.  setseed has no catalog argument names."
  (let ((analyzed (mapcar (lambda (argument)
                            (analyze-expr (if (eq (first argument) :named-arg)
                                              (third argument) argument) table))
                          arguments))
        (argument-names nil) (names nil)
        (slots (make-array 2 :initial-element nil))
        (position 0) (invalid nil) (overlapping nil))
    ;; transformFuncCall transforms every argument before ParseFuncOrColumn
    ;; checks named notation; an invalid expression takes precedence.
    (loop for argument in arguments
          for value in analyzed
          do (let* ((named (eq (first argument) :named-arg))
                    (arg-name (and named (second argument)))
                    (index (if named (position arg-name '("min" "max") :test #'equal)
                               (prog1 position (incf position)))))
               (when (and (not named) names)
                 (ereport "42601" "positional argument cannot follow named argument"))
               (when (and named (member arg-name names :test #'equal))
                 (ereport "42601" "argument name ~s used more than once" arg-name))
               (when (and named index (< index position)) (setf overlapping t))
               (when named (push arg-name names))
               (push arg-name argument-names)
               (if (and index (< index 2) (not (aref slots index)))
                   (setf (aref slots index) value)
                   (setf invalid t))))
    (let ((signature (random-call-signature analyzed (nreverse argument-names))))
      (when (and names
                 (or (string= name "setseed") invalid
                     (not (every #'identity slots))))
        (report-numeric-function-resolution-error
         name analyzed :schema schema :signature signature :named-p t :overlapping-p overlapping))
      (values (if names (coerce slots 'list) analyzed) signature))))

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
     :signature (random-call-signature analyzed (nreverse argument-names)))))

(defun scalar-builtin-named-parameters (candidates)
  (let ((builtin (first candidates)))
    (when builtin
      (let ((evaluator (scalar-builtin-evaluator builtin)))
        (when (and (consp evaluator) (eq (car evaluator) :named))
          (cddr evaluator))))))

(defvar *query-parameter-types* nil)

(declaim (ftype function query-parameter-slot))

(defun infer-query-parameter-type (raw type)
  "Assign TYPE to an unspecified parameter in a typed expression position."
  (when (and type (eq (first raw) :parameter)
             (null (query-parameter-slot (second raw) *query-parameter-types*)))
    (setf (aref *query-parameter-types* (1- (second raw))) type)))

(defun catalog-call-argument-index (raw position signature)
  (if (eq (first raw) :named-arg)
      (position (second raw) signature :key #'first :test #'equal)
      position))

(defun analyze-catalog-call-inputs (arguments table &optional signature)
  "Analyze catalog call arguments in caller order before binding their names."
  (let ((analyzed (loop for raw in arguments for position from 0
                        for named = (eq (first raw) :named-arg)
                        for input = (if named (third raw) raw)
                        for index = (catalog-call-argument-index raw position signature)
                        do (when index
                             (infer-query-parameter-type input (second (nth index signature))))
                        collect (analyze-expr input table)))
        (names nil))
    (dolist (raw arguments)
      (let ((name (and (eq (first raw) :named-arg) (second raw))))
        (when (and (null name) names)
          (ereport "42601" "positional argument cannot follow named argument"))
        (when (and name (member name names :test #'equal))
          (ereport "42601" "argument name ~s used more than once" name))
        (when name (push name names))))
    (values analyzed names)))

(defun analyze-named-builtin-arguments (name arguments table variadic signature)
  "Bind supplied arguments and defaults using the catalog parameter order."
  (multiple-value-bind (analyzed names) (analyze-catalog-call-inputs arguments table signature)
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
        (ereport "42883" "function ~a with these arguments does not exist" name))
      (loop for (parameter type default) in signature for index from 0
            unless (aref assigned index)
              do (when (eq default :required)
                   (ereport "42883" "function ~a(~a) does not exist" name (call-signature analyzed)))
                 (setf (aref slots index) (list :const default :type type :typmod -1)))
      (dolist (binding (nreverse bindings))
        (destructuring-bind (index expression type) binding
          (setf (aref slots index) (coerce-common-expression expression type))))
      (coerce slots 'list))))

(defun sql-create-physical-slot (name immediately-reserve temporary)
  (let ((slot (wal-create-physical-replication-slot
               name :immediately-reserve immediately-reserve :temporary temporary)))
    (make-sql-record :fields +physical-slot-create-result-fields+
                     :values (vector (wal-replication-slot-name slot)
                                     (or (wal-replication-slot-restart-lsn slot) +null+)))))

(defun sql-create-logical-slot (name plugin temporary twophase failover)
  (make-sql-record :fields +physical-slot-create-result-fields+
                   :values (vector name (create-sql-logical-replication-slot
                                         name plugin temporary twophase failover))))

(defun sql-advance-replication-slot (name lsn)
  (make-sql-record :fields +physical-slot-advance-result-fields+
                   :values (vector name (wal-advance-physical-replication-slot
                                         name lsn :allow-standby-logical t))))

(defun sql-drop-replication-slot (name)
  (wal-drop-replication-slot name)
  nil)

(defun analyze-call-argument-list (name arguments table &optional variadic schema
                                                          (candidates (gethash name *scalar-builtin-descriptors*)))
  "Analyze call arguments, binding supported named arguments."
  (let ((parameters (scalar-builtin-named-parameters candidates)))
    (cond (parameters
           (analyze-named-builtin-arguments name arguments table variadic parameters))
          ((scalar-builtin-call-policy-p candidates '(:catalog-nullary))
           (analyze-catalog-call-inputs arguments table))
          ((scalar-builtin-call-policy-p candidates '(:random))
           (analyze-random-arguments arguments table name schema))
          ((and (numeric-function-p name candidates)
                (some (lambda (argument) (eq (first argument) :named-arg)) arguments))
           (analyze-numeric-call-arguments name arguments table schema))
          (t (mapcar (lambda (argument)
                       (when (eq (first argument) :named-arg)
                         (ereport "0A000" "named arguments are not supported for function ~a" name))
                       (analyze-expr argument table)) arguments)))))

(defun analyze-numeric-overload (name candidates args first-type)
  "Use the preferred input type to select candidates and let the registry check the full signature."
  (analyze-scalar-builtin
   name
   (remove-if-not (lambda (builtin) (eq first-type (first (scalar-builtin-argument-types builtin))))
                  candidates)
   args *defer-function-constant-coercion-p*))

(defun analyze-basic-numeric-function (name args &optional (candidates (gethash name *scalar-builtin-descriptors*)))
  "Choose the preferred numeric domain before checking the catalog signature."
  (let* ((argument (first args))
         (unknown-p (in-unknown-constant-p argument))
         (type (expr-type argument)))
    ;; C also considers macaddr and macaddr8 when the unary argument is unknown.
    (when (and (string= name "trunc") (null (rest args)) unknown-p)
      (ereport "42725" "function ~a(~a) is not unique" name (call-signature args)))
    (analyze-numeric-overload name candidates args
                              (cond ((= (length args) 2) :numeric)
                                    ((and (not unknown-p)
                                          (or (string= name "abs") (eq type :numeric)))
                                     type)
                                    (t :float8)))))

(defun sql-finite-numeric-scale (value)
  (if (sql-numeric-special-p value) +null+ (sql-numeric-scale value)))

(defun sql-finite-numeric-min-scale (value)
  (if (sql-numeric-special-p value) +null+ (sql-numeric-min-scale value)))

(defun sql-numeric-increment (value)
  (sql-numeric-arithmetic "+" value 1))

(defun sql-numeric-smaller (left right)
  "Choose the right operand on a tie, preserving its display scale."
  (if (minusp (sql-numeric-compare left right)) left right))

(defun sql-numeric-larger (left right)
  "Choose the right operand on a tie, preserving its display scale."
  (if (plusp (sql-numeric-compare left right)) left right))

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
  (cond
    ((= (length args) 2)
     (let* ((result-type (scalar-builtin-result-type
                          (find :anycompatible candidates
                                :key (lambda (builtin) (first (scalar-builtin-argument-types builtin))))))
            (operand (first args)) (array (second args))
            (element (if (eq (expr-type array) :int2vector) :int2
                         (sql-array-element-type (expr-type array)))))
       (unless (or element (in-unknown-constant-p array))
         (ereport "42883" "function width_bucket(~a) does not exist" (call-signature args)))
       (when (and element (not (in-unknown-constant-p operand))
                  (not (eq (sql-type-category element) (sql-type-category (expr-type operand)))))
         (ereport "42883" "function width_bucket(~a) does not exist" (call-signature args)))
       ;; anycompatible considers the scalar before the array element.  Keep
       ;; this order: equally coercible types can retain the first candidate.
       (let* ((probe (and element (list :col 0 :type element :typmod -1)))
              (type (handler-case
                        (common-expression-type (if probe (list operand probe) (list operand)) "width_bucket")
                      (pg-error (error)
                        (if (member (pg-error-sqlstate error) '("42804" "42846") :test #'string=)
                            (ereport "42883" "function width_bucket(~a) does not exist" (call-signature args))
                            (error error)))))
              (array-type (sql-array-type type)))
         ;; Candidate compatibility is already checked; array type materialization
         ;; follows the aggregate decoration check in ParseFuncOrColumn.
         (when *defer-function-constant-coercion-p*
           (return-from analyze-width-bucket (list :func "width_bucket" args :type result-type :typmod -1)))
         ;; Like get_array_type in polymorphic resolution, this lookup happens
         ;; before argument coercion or strict NULL evaluation. Ordinary array
         ;; types have no array type of their own; int2vector is exceptional
         ;; because pg_type also defines int2vector[] over it.
         (unless array-type
           (ereport "42704" "could not find array type for data type ~a"
                    (typed-arg-name (list :col 0 :type type))))
         (list :func "width_bucket"
               (list (coerce-common-expression operand type)
                     (if (eq (expr-type array) :int2vector)
                         (list :cast array :type array-type :typmod -1)
                         (coerce-common-expression array array-type)))
               :type result-type :typmod -1))))
    ((= (length args) 4)
     (analyze-numeric-overload "width_bucket" candidates args
                               (preferred-numeric-input-type (subseq args 0 3))))
    (t (ereport "42883" "function width_bucket(~a) does not exist" (call-signature args)))))

(defun sql-width-bucket-timetz-bytes (elements)
  "Serialize non-NULL timetz elements in the tested C peer's little-endian 16-byte aligned layout.
The 12-byte payload contains an int64 time and int32 zone followed by padding."
  (let ((bytes (make-array (* 16 (length elements)) :element-type '(unsigned-byte 8) :initial-element 0)))
    (loop for value across elements for offset from 0 by 16 do
      (dotimes (i 8)
        (setf (aref bytes (+ offset i)) (ldb (byte 8 (* i 8)) (sql-timetz-microseconds value))))
      (dotimes (i 4)
        (setf (aref bytes (+ offset 8 i)) (ldb (byte 8 (* i 8)) (sql-timetz-zone-west value)))))
    bytes))

(defun sql-width-bucket-timetz-at (bytes index)
  "Decode a timetz at INDEX using C width_bucket_array_fixed's 12-byte typlen stride.
The tested peer stores aligned 16-byte elements, so later reads can span elements;
this models that platform-specific behavior rather than a portable C layout."
  (let ((offset (* 12 index)))
    (labels ((signed-word (start count)
               (let ((word (loop for i below count
                                 sum (ash (aref bytes (+ offset start i)) (* i 8)))))
                 (if (logbitp (1- (* count 8)) word) (- word (ash 1 (* count 8))) word))))
      (make-sql-timetz (signed-word 0 8) (signed-word 8 4)))))

(defun sql-width-bucket-timetz-compare (left right)
  "Compare the decoded fields using the tested C peer's wrapping int64 time arithmetic.
Zone-west breaks ties after comparing time plus zone-west in microseconds."
  (labels ((wrap64 (number)
             (let ((value (logand number #xffffffffffffffff)))
               (if (logbitp 63 value) (- value (ash 1 64)) value)))
           (key (value)
             (wrap64 (+ (sql-timetz-microseconds value)
                        (* (sql-timetz-zone-west value) 1000000)))))
    (let ((a (key left)) (b (key right)))
      (cond ((< a b) -1) ((> a b) 1)
            ((< (sql-timetz-zone-west left) (sql-timetz-zone-west right)) -1)
            ((> (sql-timetz-zone-west left) (sql-timetz-zone-west right)) 1)
            (t 0)))))

(defun sql-width-bucket-array (value array)
  ;; C width_bucket_array searches ascending thresholds for the first greater value.
  (when (> (length (sql-array-dimensions array)) 1)
    (ereport "2202E" "thresholds must be one-dimensional array"))
  (let* ((timetz-p (eq (sql-array-element-type-id array) :timetz))
         (elements (sql-array-elements array)))
    (when (find +null+ elements)
      (ereport "22004" "thresholds array must not contain NULLs"))
    (let ((left 0) (right (length elements))
                   (bytes (and timetz-p (sql-width-bucket-timetz-bytes elements))))
      (loop while (< left right)
            for mid = (floor (+ left right) 2)
            for comparison = (if timetz-p
                                 (sql-width-bucket-timetz-compare value (sql-width-bucket-timetz-at bytes mid))
                                 (compare-3way value (aref elements mid)))
            do (if (< comparison 0) (setf right mid) (setf left (1+ mid))))
      left)))

(defun sql-width-bucket-range (operand bound1 bound2 count)
  ;; C width_bucket_float8/width_bucket_numeric: equal-width ascending or
  ;; descending buckets, with exterior buckets 0 and COUNT+1.
  (when (<= count 0) (ereport "2201G" "count must be greater than zero"))
  (let* ((float-p (floatp bound1))
         (nan-p (lambda (v) (if float-p (sb-ext:float-nan-p v) (eq v :numeric-nan))))
         (infinite-p (lambda (v) (if float-p (sb-ext:float-infinity-p v)
                                     (member v '(:numeric-positive-infinity :numeric-negative-infinity)))))
         (compare (if float-p #'sql-float-compare #'sql-numeric-compare)))
    (when (or (funcall nan-p bound1) (funcall nan-p bound2))
      (ereport "2201G" "lower and upper bounds cannot be NaN"))
    (when (or (funcall infinite-p bound1) (funcall infinite-p bound2))
      (ereport "2201G" "lower and upper bounds must be finite"))
    (let ((direction (funcall compare bound1 bound2)))
      (when (zerop direction) (ereport "2201G" "lower bound cannot equal upper bound"))
      (let ((first-cmp (funcall compare operand bound1))
            (second-cmp (funcall compare operand bound2)))
        (cond ((if (minusp direction) (< first-cmp 0) (> first-cmp 0)) 0)
              ((if (minusp direction) (>= second-cmp 0) (<= second-cmp 0))
               (when (= count +int4-max+) (ereport "22003" "integer out of range"))
               (1+ count))
              (float-p
               (let* ((a (if (minusp direction) operand bound1))
                      (b (if (minusp direction) bound1 operand))
                      (upper (if (minusp direction) bound2 bound1))
                      (lower (if (minusp direction) bound1 bound2))
                      (wide (> (- (rational upper) (rational lower)) (rational most-positive-double-float)))
                      (fraction (if wide
                                    (/ (- (/ a 2d0) (/ b 2d0)) (- (/ upper 2d0) (/ lower 2d0)))
                                    (/ (- a b) (- upper lower)))))
                 (1+ (min (1- count) (truncate (* count fraction))))))
              (t (1+ (floor (* count (- (sql-numeric-rational operand)
                                        (sql-numeric-rational bound1)))
                            (- (sql-numeric-rational bound2)
                               (sql-numeric-rational bound1))))))))))

(defun analyze-numeric-function (name candidates args schema &optional signature)
  "Resolve a numeric catalog call, retaining its original diagnostic signature.
Argument transformation and named-notation validation happen before this call,
so a nested argument error keeps its own diagnostics."
  (handler-case
      (cond
        ((string= name "width_bucket")
         (analyze-width-bucket args candidates))
        ((member name '("abs" "sign" "round" "trunc" "ceil" "ceiling" "floor"
                        "sqrt" "exp" "ln" "log" "log10")
                 :test #'string=)
         (analyze-basic-numeric-function name args candidates))
        ((member name '("power" "pow") :test #'string=)
         (analyze-power-function name args candidates))
        (t (analyze-scalar-builtin name candidates args
                                   *defer-function-constant-coercion-p*)))
    (pg-error (condition)
      (if (member (pg-error-sqlstate condition) '("42883" "42725") :test #'string=)
          (report-numeric-function-resolution-error
           name args :schema schema :signature signature
                     :ambiguous-p (string= (pg-error-sqlstate condition) "42725"))
          (error condition)))))

(defun report-qualified-numeric-call-error (name schema arguments table order)
  "Report lookup failure for a supported numeric name outside pg_catalog."
  ;; C transformFuncCall transforms every argument before ParseFuncOrColumn
  ;; checks named notation; FuncnameGetCandidates then resolves the explicit
  ;; schema.  Preserve that order even when the schema cannot contain the
  ;; supported builtin, and retain the uncoerced types for the signature.
  (let ((args (mapcar (lambda (argument)
                        (analyze-expr (if (eq (first argument) :named-arg)
                                          (third argument) argument) table))
                      arguments))
        (names nil)
        (argument-names nil))
    (dolist (argument arguments)
      (let ((arg-name (and (eq (first argument) :named-arg) (second argument))))
        (when (and (null arg-name) names)
          (ereport "42601" "positional argument cannot follow named argument"))
        (when (and arg-name (member arg-name names :test #'equal))
          (ereport "42601" "argument name \"~a\" used more than once" arg-name))
        (when arg-name (push arg-name names))
        (push arg-name argument-names)))
    (unless (member schema '("public" "pg_catalog") :test #'string=)
      (ereport "3F000" "schema \"~a\" does not exist" schema))
    ;; ParseFuncOrColumn adds this aggregate hint only for multiple sort keys.
    (ereport "42883" "function ~a.~a(~a) does not exist"
             schema name (random-call-signature args (nreverse argument-names))
             :detail (when (> (length order) 1)
                       "No aggregate function matches the given name and argument types.")
             :hint (when (> (length order) 1)
                     "Perhaps you misplaced ORDER BY; ORDER BY must appear after all regular arguments of the aggregate."))))

(defun check-qualified-numeric-function-call (expr table)
  (let ((schema (getf (cdddr expr) :schema))
        (name (second expr)))
    (when (and schema (not (string= schema "pg_catalog"))
               (numeric-function-p name))
      (report-qualified-numeric-call-error name schema (third expr) table
                                           (getf (cdddr expr) :call-order)))))

(defvar *view-literal-bindings* nil
  "Map view syntax nodes to constants resolved at definition time.")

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
  "Validate sequence-function literals and bind their regclass identity in views."
  (let ((argument (first arguments)))
    (when (and (not *defer-function-constant-coercion-p*)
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
                    (loop for sequence being the hash-values of (database-sequences (current-database))
                          when (eql oid (pg-sequence-oid sequence)) return sequence)
                    (or (find-table-by-oid oid) (find-index-by-oid oid)
                        (lookup-sql-system-relation oid))
                    oid))))
              (t
               (multiple-value-bind (name sequence relation) (check-sequence-function-relation literal)
                 (record-view-regclass-literal syntax name sequence relation))))))
    (cons argument (mapcar #'coerce-common-expression (rest arguments) (rest types)))))

(defun check-sequence-function-relation (name &optional require-sequence-p)
  "Resolve a sequence call's relation without relocking an analysis caller.

Unknown literals name any relation, like regclassin.  Check the sequence kind
only when a non-NULL call executes; explicit text arguments arrive here then."
  (flet ((check-relation ()
           (let ((sequence (lookup-sequence name))
                 (relation (or (lookup-table name) (lookup-index name))))
             (unless (or sequence relation)
               (ereport "42P01" "relation \"~a\" does not exist" name))
             (when (and require-sequence-p (not sequence))
               (ereport "42809" "\"~a\" is not a sequence" name))
             (values name sequence relation))))
    (if (sb-thread:holding-mutex-p *write-lock*)
        (check-relation)
        (with-write-lock (check-relation)))))

(defun analyze-json-constructor (name candidates args variadic)
  "Resolve a variadic-any JSON constructor while retaining the caller's argument types."
  (let ((arity (length args)))
    (when (> arity 100)
      (ereport "54023" "cannot pass more than 100 arguments to a function"))
    (when variadic
      (unless (= arity 1)
        (ereport "42883" "function ~a(~a) does not exist" name (call-signature args)))
      (let ((type (expr-type (first args))))
        (unless (or (sql-array-element-type type) (eq type :int2vector))
          (ereport "42804" "VARIADIC argument must be an array"))))
    (let ((builtin (scalar-builtin-for-evaluation candidates arity (first args))))
      (list :func name args :type (scalar-builtin-result-type builtin) :typmod -1
                            :variadic variadic))))

(defun scalar-builtin-variadic-analyzer (builtin)
  "Find the input-packing policy for a registered variadic evaluator."
  (let ((evaluator (scalar-builtin-evaluator builtin)))
    (when (and (consp evaluator) (member (first evaluator) '(:call :iterator)))
      (third evaluator))))
