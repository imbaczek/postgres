;;;; Scalar builtin signatures, polymorphic inputs and ranking checks.

(in-package #:pg)

(defun scalar-builtin-iterator (builtin)
  (when builtin
    (let ((evaluator (scalar-builtin-evaluator builtin)))
      (when (and (consp evaluator) (eq (car evaluator) :iterator))
        (second evaluator)))))

(defun scalar-builtin-for-evaluation (candidates arity first-argument)
  "Resolve by arity, then by the first analyzed input for same-arity overloads."
  (let ((first-type (expr-type first-argument))
        (match nil)
        (implicit-match nil)
        (ambiguous-p nil))
    (dolist (candidate candidates (if ambiguous-p implicit-match match))
      (let ((types (scalar-builtin-argument-types candidate)))
        (when (if (member :variadic-any types) (>= arity (length types)) (= arity (length types)))
          (when (eq first-type (first types)) (return candidate))
          ;; Stored unary text calls can still carry their original varchar or name input.
          (when (and (= arity 1) (member first-type '(:varchar :name))
                     (eq (first types) :text) (scalar-builtin-implicit-arguments-p candidate))
            (setf implicit-match candidate))
          (when match (setf ambiguous-p t))
          (setf match candidate))))))

(defun scalar-builtin-match-p (builtin arguments)
  (let ((types (scalar-builtin-argument-types builtin))
        (policy (scalar-builtin-implicit-arguments-p builtin)))
    (and (= (length arguments) (length types))
         (or (not (eq policy :array-comparison))
             (some #'in-unknown-constant-p arguments)
             (eq (expr-type (first arguments)) (expr-type (second arguments))))
         (loop for argument in arguments for type in types for position from 0
               always (cond ((eq policy :admin) (admin-arg-coercible-p argument type))
                            ((and (eq policy :sequence) (zerop position))
                             (if (in-unknown-constant-p argument)
                                 (eq type :regclass)
                                 (or (eq (expr-type argument) type)
                                     (and (eq type :regclass)
                                          (eq (first argument) :const)
                                          (get-properties (cddr argument)
                                                          '(:view-sequence-oid :view-nonsequence-oid
                                                            :view-missing-regclass-oid))))))
                            ((eq policy :identity) (or (eq type :any) (eq (expr-type argument) type)))
                            ((in-unknown-constant-p argument) t)
                            ((member type '(:any :anyelement :anycompatible)) t)
                            ((eq type :anynonarray)
                             (let ((input-type (expr-type argument)))
                               (not (or (member input-type '(:int2vector :oidvector))
                                        (sql-array-element-type input-type)))))
                            ((member type '(:anyarray :anycompatiblearray))
                             (or (eq (expr-type argument) :int2vector)
                                 (and (eq (expr-type argument) :oidvector)
                                      (or (member policy '(:array-shape :array-comparison :array-search))
                                          (eq (scalar-builtin-result-type builtin) :anyelement)))
                                 (sql-array-element-type (expr-type argument))))
                            (policy (sql-implicit-coercion-p (expr-type argument) type))
                            (t (eq (expr-type argument) type)))))))

(defun select-ranked-callable (name candidates arguments &optional argument-names procedure-p missing-hint)
  "Return the unique winning candidate or report the corresponding lookup error."
  (cond ((null candidates)
         (ereport "42883" "~:[function~;procedure~] ~a(~a) does not exist"
                  procedure-p name (call-signature arguments argument-names)
                  :hint missing-hint))
        ((rest candidates)
         (ereport "42725" "~:[function~;procedure~] ~a(~a) is not unique"
                  procedure-p name (call-signature arguments argument-names)
                  :hint (when procedure-p "You might need to add explicit type casts.")))
        (t (first candidates))))

(defun catalog-vector-as-array (input)
  "Adapt catalog vectors to array expressions while retaining their zero lower bound."
  (case (expr-type input)
    (:int2vector (list :cast input :type :int2-array :typmod -1))
    (:oidvector (list :cast input :type :oid-array :typmod -1))
    (otherwise input)))

(defun array-comparison-input-type (arguments)
  "Resolve the shared concrete type of two anyarray inputs."
  (let ((known (find-if-not #'in-unknown-constant-p arguments)))
    (unless known
      (ereport "42804" "could not determine polymorphic type because input has type unknown"))
    (expr-type known)))

(defun array-search-input-types (name arguments)
  "Resolve a compatible array and its scalar operands in call order."
  (destructuring-bind (array needle &optional third) arguments
    (let* ((replacement-p (string= name "array_replace"))
           (array-type (expr-type array))
           (element (case array-type
                      (:int2vector :int2)
                      (:oidvector :oid)
                      (otherwise (sql-array-element-type array-type))))
           (operands (append (when element (list (list :col 0 :type element :typmod -1)))
                             (list needle)
                             (when replacement-p (list third))))
           (type (handler-case (common-expression-type operands name)
                   (pg-error (condition)
                     (if (member (pg-error-sqlstate condition) '("42804" "42846") :test #'equal)
                         (ereport "42883" "function ~a(~a) does not exist" name (call-signature arguments))
                         (error condition))))))
      (list* (or (sql-array-type type)
                 (ereport "42704" "could not find array type for data type ~a"
                          (sql-format-type-name type -1)))
             type (when third (list (if replacement-p type :int4)))))))

(defun check-trunc-overload-ambiguity (name arguments)
  ;; C also considers macaddr and macaddr8 when the unary argument is unknown.
  (when (and (string= name "trunc") (null (rest arguments))
             (in-unknown-constant-p (first arguments)))
    (ereport "42725" "function ~a(~a) is not unique" name (call-signature arguments))))

(defun width-bucket-threshold-type (arguments)
  "Choose the compatible scalar type for an operand and array of thresholds."
  (destructuring-bind (operand array) arguments
    (let ((element (if (eq (expr-type array) :int2vector) :int2
                       (sql-array-element-type (expr-type array)))))
      (unless (and (or element (in-unknown-constant-p array))
                   (or (null element) (in-unknown-constant-p operand)
                       (eq (sql-type-category element) (sql-type-category (expr-type operand)))))
        (ereport "42883" "function width_bucket(~a) does not exist" (call-signature arguments)))
      ;; anycompatible considers the scalar before the array element.
      (handler-case
          (common-expression-type
           (if element (list operand (list :col 0 :type element :typmod -1)) (list operand))
           "width_bucket")
        (pg-error (error)
          (if (member (pg-error-sqlstate error) '("42804" "42846") :test #'string=)
              (ereport "42883" "function width_bucket(~a) does not exist" (call-signature arguments))
              (error error)))))))

(defun width-bucket-threshold-array-type (type)
  (or (sql-array-type type)
      (ereport "42704" "could not find array type for data type ~a"
               (typed-arg-name (list :col 0 :type type)))))

(defun sql-array-argument-element-type (type)
  "Return the element type of arrays and the catalog's array-shaped vector types."
  (case type
    (:int2vector :int2)
    (:oidvector :oid)
    (otherwise (sql-array-element-type type))))

(defun scalar-builtin-variadic-analyzer (builtin)
  "Find the input-packing policy for a registered variadic evaluator."
  (let ((evaluator (scalar-builtin-evaluator builtin)))
    (when (and (consp evaluator) (member (first evaluator) '(:call :iterator)))
      (third evaluator))))

(defun analyze-routine-argument-default (default)
  "Stored defaults are bound at definition. Native metadata also uses literals."
  (ecase (first default)
    (:bound-default (second default))
    ((:const :bool) (analyze-expr default nil))))
