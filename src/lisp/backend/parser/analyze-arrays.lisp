;;;; Array literals, array and JSONB subscripts and quantified comparisons.

(in-package #:pg)

(defun map-analyzed-array-access-operands (function expression)
  "Copy array access for constant folding, with bounds before the base.
Visit present uppers before lowers and preserve omitted bounds."
  (let* ((copy (copy-list expression))
         (indices (third expression))
         (mapped
           (ecase (first expression)
             (:array-subscript (mapcar function indices))
             (:array-slice
              (flet ((map-bound (bound) (when bound (funcall function bound))))
                (let* ((uppers (mapcar (lambda (pair) (map-bound (second pair))) indices))
                       (lowers (mapcar (lambda (pair) (map-bound (first pair))) indices)))
                  (mapcar #'list lowers uppers)))))))
    (setf (third copy) mapped
          (second copy) (funcall function (second expression)))
    copy))

(defun analyze-array-literal (expression scope &optional target-element)
  (let* ((raw-items (second expression))
         (items (mapcar (lambda (item)
                          (if (and target-element (eq (first item) :array-literal))
                              (analyze-array-literal item scope target-element)
                              (analyze-common-type-input item scope t)))
                        raw-items)))
    (unless (or items target-element) (ereport "42P18" "cannot determine type of empty array"))
    (let* ((multidims (some (lambda (item) (and item (sql-array-element-type (expr-type item)))) items))
           (type (if target-element
                     (if multidims (sql-array-type target-element) target-element)
                     (common-expression-type (remove nil items) "ARRAY")))
           (array-type (or (and (sql-array-element-type type) type) (sql-array-type type))))
      (unless array-type (ereport "0A000" "ARRAY element type ~a is not supported" type))
      (let ((coerced
              (mapcar (lambda (raw item)
                        (cond
                          ((null item) (resolve-deferred-query-parameter raw type scope))
                          ((or (not target-element) (in-unknown-constant-p item)
                               (eq (expr-type item) type))
                           (coerce-common-expression item type))
                          ((sql-cast-allowed-p (expr-type item) type)
                           (inherit-expression-collation
                            (list :cast item :type type :typmod -1) (list item)))
                          (t (ereport "42846" "cannot cast type ~a to ~a" (expr-type item) type))))
                      raw-items items)))
        (inherit-expression-collation
         (list :array coerced :type array-type :typmod -1 :multidims multidims)
         coerced)))))

(defun analyze-array-index (raw scope)
  "Analyze and coerce an array index as an integer assignment."
  (infer-query-parameter-type raw :int4)
  (let ((index (analyze-expr raw scope)))
    (cond ((in-unknown-constant-p index) (coerce-in-constant index :int4))
          ((eq (expr-type index) :int4) index)
          ((member (expr-type index) '(:int2 :int8 :oid :numeric :float4 :float8))
           (list :cast index :type :int4 :typmod -1))
          (t (ereport "42804" "array subscript must have type integer")))))

(defun analyze-jsonb-subscript-index (raw scope)
  "Resolve a JSONB path component to PostgreSQL's integer or text input type."
  (when (untyped-query-parameter-occurrence-p raw)
    (return-from analyze-jsonb-subscript-index
      (resolve-deferred-query-parameter raw :text scope)))
  (let* ((input (analyze-expr raw scope))
         (type (expr-type input)))
    (when (in-unknown-constant-p input)
      (return-from analyze-jsonb-subscript-index (coerce-in-constant input :text)))
    (let ((integer-p (sql-implicit-coercion-p type :int4))
          (text-p (sql-implicit-coercion-p type :text)))
      (when (if integer-p text-p (not text-p))
        (ereport "42804" "subscript type ~a is not supported" (sql-type-display-name type)
                 :hint (if integer-p
                           "jsonb subscript must be coercible to only one type, integer or text."
                           "jsonb subscript must be coercible to either integer or text.")))
      (let ((target (if integer-p :int4 :text)))
        (if (eq type target) input
            (list :cast input :type target :typmod -1))))))

(defun analyze-array-subscript-container (raw scope)
  "Check the container before resolving indices, as transformContainerSubscripts does."
  (let* ((input (analyze-type-neutral-expression raw scope))
         ;; Catalog vectors retain their zero lower bound when used as arrays.
         (array (catalog-vector-as-array input))
         (type (expr-type array))
         (element-type (sql-array-element-type type)))
    (unless (or element-type (eq type :jsonb))
      (ereport "42804" "cannot subscript type ~a because it does not support subscripting"
               (if (or (eq type :unknown) (in-unknown-constant-p input))
                   "unknown"
                   (sql-type-display-name type))))
    (values array element-type)))

(defun analyze-array-subscript (expression scope)
  "Analyze an array element or JSONB path reference."
  (multiple-value-bind (array element-type)
      (analyze-array-subscript-container (second expression) scope)
    (when (eq (expr-type array) :jsonb)
      (return-from analyze-array-subscript
        (list :array-subscript array
              (mapcar (lambda (raw) (analyze-jsonb-subscript-index raw scope)) (third expression))
              :type :jsonb :typmod -1)))
    (let ((indices
            (mapcar (lambda (raw) (analyze-array-index raw scope))
                    (third expression))))
      (when (> (length indices) 6)
        (ereport "54000" "number of array dimensions exceeds the maximum allowed"))
      (inherit-expression-collation
       (list :array-subscript array indices :type element-type :typmod (expr-typmod array))
       (list array)))))

(defun analyze-array-slice (expression scope)
  "Resolve slice bounds while retaining omitted bounds."
  (let ((array (analyze-array-subscript-container (second expression) scope)))
    (when (eq (expr-type array) :jsonb)
      (ereport "42804" "jsonb subscript does not support slices"))
    (let ((bounds
            (mapcar (lambda (dimension)
                      (mapcar (lambda (raw) (when raw (analyze-array-index raw scope)))
                              dimension))
                    (third expression))))
      (when (> (length bounds) 6)
        (ereport "54000" "number of array dimensions exceeds the maximum allowed"))
      (inherit-expression-collation
       (list :array-slice array bounds :type (expr-type array) :typmod (expr-typmod array))
       (list array)))))

(defun analyze-scalar-array-argument (raw scope)
  (let ((array (analyze-expr raw scope)))
    (if (and (in-unknown-constant-p array) (stringp (second array)))
        (inherit-expression-collation
         (list :const (sql-text-array-input (second array)) :type :text-array :typmod -1
               :infer-element-type t)
         (list array))
        array)))

(defun analyze-any-expression (expression scope)
  (let* ((operator (second expression))
         (pattern-p (pattern-comparison-operator-p operator))
         (raw-left (third expression))
         (left (analyze-common-type-input raw-left scope t))
         (raw (fourth expression))
         (array-type
           (sql-array-type
            (cond (pattern-p (pattern-operand-type operator left))
                  ((and left (not (eq (expr-type left) :varchar))) (expr-type left))
                  (t :text))))
         (array (if (and array-type (untyped-query-parameter-occurrence-p raw))
                    (resolve-deferred-query-parameter raw array-type scope)
                    (analyze-scalar-array-argument raw scope)))
         (element (sql-array-argument-element-type (expr-type array)))
         (infer-element-p (and (eq (first array) :const)
                               (getf (cddr array) :infer-element-type))))
    (unless left
      (let ((type (cond ((or infer-element-p (in-unknown-constant-p array)) :text)
                        (element
                         (let ((peer (list :col 0 :type element)))
                           (if pattern-p (pattern-operand-type operator peer)
                               (comparison-parameter-type peer)))))))
        (unless type (report-unresolved-query-parameter (second (query-parameter-under-collation raw-left))))
        (setf left (resolve-deferred-query-parameter raw-left type scope))))
    (when (and (in-unknown-constant-p array) (eq (second array) +null+))
      (when pattern-p (setf left (first (coerce-pattern-operands operator left array))))
      (return-from analyze-any-expression
        (list (first expression) operator left array :type :bool :typmod -1)))
    (unless element (ereport "42809" "ANY requires a supported array argument"))
    (let* ((peer (list :const +null+
                       :type (cond ((not infer-element-p) element)
                                   (pattern-p (pattern-operand-type operator left))
                                   (t (expr-type left)))
                       :typmod -1 :explicit-cast t))
           (operands (if pattern-p (coerce-pattern-operands operator left peer)
                         (analyze-comparison-operands left peer operator t)))
           (comparison-array (if infer-element-p
                                 (inherit-expression-collation
                                  (list :col 0 :type (sql-array-type (expr-type (second operands))))
                                  (list array))
                                 array))
           (indeterminate-p
             (eql (scalar-comparison-collation
                   left comparison-array (list (first operands) comparison-array)) 0)))
      (when infer-element-p
        ;; C inputs literal arrays at analysis time, including dead CASE arms.
        (let ((target (expr-type (second operands))))
          (setf array (list :scalar-array-const
                            (map 'vector (lambda (value) (sql-cast-value value :text target -1))
                                 (second array)))
                element target)
          (when *view-literal-bindings*
            (let ((array-type (sql-array-type target)))
              (when array-type
                (bind-persistent-constant
                 raw (inherit-expression-collation
                      (append array (list :type array-type :typmod -1))
                      (list comparison-array))))))))
      (let ((result (list (first expression) operator (first operands) array
                          :element-source element :element-target (expr-type (second operands))
                          :type :bool :typmod -1)))
        (when indeterminate-p
          (nconc result (list :indeterminate-collation-p t)))
        result))))
