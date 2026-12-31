;;;; Resolve comparison operands, collation, rows, NULLIF and IN lists.

(in-package #:pg)

(defun expression-contains-column-p (form)
  "Detect row references in local executable operands, including IN lists."
  (some-local-plan-expression
   (lambda (node walk)
     (declare (ignore walk))
     (member (first node) '(:col :whole-row :tableoid)))
   form))

(defun report-operator-resolution-error (operator arguments &optional ambiguous-p)
  "Report C op_error's signature and cast advice without coercing operands."
  (let* ((unary-p (= (length arguments) 1))
         (types (mapcar (lambda (argument)
                          (if (in-unknown-constant-p argument)
                              "unknown" (typed-arg-name argument))) arguments))
         (signature (if unary-p (cons operator types)
                        (list (first types) operator (second types)))))
    (ereport (if ambiguous-p "42725" "42883") "~a: ~{~a~^ ~}"
             (if ambiguous-p "operator is not unique" "operator does not exist") signature
             :detail (cond (ambiguous-p "Could not choose a best candidate operator.")
                           (unary-p "No operator of that name accepts the given argument type.")
                           (t "No operator of that name accepts the given argument types."))
             :hint (if (and unary-p (not ambiguous-p))
                       "You might need to add an explicit type cast."
                       "You might need to add explicit type casts."))))

(defun comparison-parameter-type (other)
  "Choose a type for an unknown comparison input.
For types with same-type comparison operators, binary_oper_exact assumes
the known operand's type. VARCHAR comparisons use the TEXT operator."
  (if (or (null other) (in-unknown-constant-p other))
      :text
      (let ((type (expr-type other)))
        (cond ((eq type :varchar) :text)
              ((pg.sql-types::sql-oid-alias-type-p type) :oid)
              ;; The anyarray comparison signatures bind both inputs to the
              ;; concrete array type of the known operand.
              ((sql-array-element-type type) type)
              ((member type '(:bool :int2 :int4 :int8 :numeric :float4 :float8 :text :name :oid
                              :date :time :timetz :timestamp :timestamptz :interval :uuid :inet :bytea :bit :varbit :jsonb
                              :pg-lsn :char :int2vector :oidvector :oid8 :xid :xid8))
               type)))))

(defun distinctness-operator-p (operator)
  "Recognize the null-safe equality operators represented as binary nodes."
  (member operator '("IS DISTINCT FROM" "IS NOT DISTINCT FROM") :test #'string=))

(defun scalar-comparison-collation (left right &optional (resolved (list left right)))
  "Use the resolved type of an unknown literal and preserve explicit collation.
The original typed operands retain their collation through internal casts."
  (let ((inputs (loop for original in (list left right) for operand in resolved
                      collect (if (and (in-unknown-constant-p original)
                                       (not (eq original operand))
                                       (not (nth-value 1 (expr-collation original))))
                                  (list :col 0 :type (expr-type operand))
                                  original))))
    (when (some (lambda (input) (plusp (sql-type-collation-oid (expr-type input)))) inputs)
      (or (merge-expression-collations inputs)
          (when (some (lambda (input)
                        (and (member (first input) '(:col :outer-ref))
                             (plusp (sql-type-collation-oid (expr-type input)))
                             (zerop (expr-collation input))))
                      inputs)
            0)))))

(defun in-list-common-type (expressions)
  "Choose the supported common type for the non-column operands of IN."
  (let* ((types (mapcar #'expr-type (remove-if #'in-unknown-constant-p expressions)))
         (type (or (first types) :text))
         (category (cond ((member type '(:int2 :int4 :int8 :oid :numeric :float4 :float8)) :numeric)
                         ((member type '(:text :varchar :name)) :string)
                         ((eq type :bool) :bool)
                         (t type))))
    (unless (every (lambda (item)
                     (case category
                       (:numeric (member item '(:int2 :int4 :int8 :oid :numeric :float4 :float8)))
                       (:string (member item '(:text :varchar :name)))
                       (:bool (eq item :bool))
                       (otherwise (eq item type))))
                   types)
      (return-from in-list-common-type nil))
    (when (eq category :numeric)
      (cond ((member :oid types) (setf type :oid))
            ((member :float8 types) (setf type :float8))
            ((member :float4 types) (setf type :float4))
            ((member :numeric types) (setf type :numeric))
            ((member :int8 types) (setf type :int8))
            ((member :int4 types) (setf type :int4))))
    (when (and (eq category :string) (member :text types)) (setf type :text))
    type))

(defun coerce-in-operands (expressions)
  (let ((type (in-list-common-type expressions)))
    (when type
      (mapcar (lambda (expr)
                (if (member type '(:numeric :float4 :float8))
                    (coerce-common-expression expr type)
                    (let ((coerced (coerce-in-constant expr type)))
                      (if (eq type :oid) (coerce-numeric-expression-to-oid coerced) coerced))))
              expressions))))

(defun analyze-comparison-operands (left right &optional (operator "=") preserve-mixed-datetime-p)
  "Coerce unknown constants, and resolve new catalog types before value comparison.
JSON has no comparison operators, even though its stored value is text."
  (when (and (or (eq (expr-type left) :aclitem) (eq (expr-type right) :aclitem))
             (not (or (string= operator "=") (distinctness-operator-p operator))))
    (report-operator-resolution-error operator (list left right)))
  (cond
    ((and (in-unknown-constant-p left) (not (in-unknown-constant-p right)))
     (setf left (coerce-in-constant left (expr-type right))))
    ((and (in-unknown-constant-p right) (not (in-unknown-constant-p left)))
     (setf right (coerce-in-constant right (expr-type left)))))
  (when (or (eq (expr-type left) :aclitem) (eq (expr-type right) :aclitem))
    (unless (and (eq (expr-type left) :aclitem) (eq (expr-type right) :aclitem))
      (report-operator-resolution-error operator (list left right)))
    (return-from analyze-comparison-operands (list left right)))
  (when (or (eq (expr-type left) :xid) (eq (expr-type right) :xid))
    (unless (and (member operator '("=" "<>") :test #'string=)
                 (eq (expr-type left) :xid)
                 (member (expr-type right) '(:xid :int2 :int4)))
      (report-operator-resolution-error operator (list left right)))
    (return-from analyze-comparison-operands
      ;; The C cross-type comparison interprets the signed input's bits as an XID.
      (list left (if (eq (expr-type right) :xid)
                     right
                     (list :cast right :type :oid :typmod -1 :xid-comparison-p t)))))
  (when (and (or (eq (expr-type left) :oid8) (eq (expr-type right) :oid8))
             (every (lambda (expression) (member (expr-type expression) '(:int2 :int4 :int8 :oid8)))
                    (list left right)))
    (unless (eq (expr-type left) :oid8) (setf left (list :cast left :type :oid8 :typmod -1)))
    (unless (eq (expr-type right) :oid8) (setf right (list :cast right :type :oid8 :typmod -1))))
  (flet ((oid-family-p (type)
           (or (eq type :oid) (pg.sql-types::sql-oid-alias-type-p type))))
    (when (and (or (oid-family-p (expr-type left)) (oid-family-p (expr-type right)))
               (every (lambda (expression)
                        (let ((type (expr-type expression)))
                          (or (oid-family-p type) (member type '(:int2 :int4 :int8)))))
                      (list left right)))
      (setf left (coerce-numeric-expression-to-oid left)
            right (coerce-numeric-expression-to-oid right))))
  (let ((left-type (expr-type left)) (right-type (expr-type right)))
    (when (or (member left-type '(:char :int2vector))
              (member right-type '(:char :int2vector)))
      (cond
        ((eq left-type right-type))
        ((and (member left-type '(:char :text :varchar :name))
              (member right-type '(:char :text :varchar :name)))
         (setf left (list :cast left :type :text :typmod -1)
               right (list :cast right :type :text :typmod -1)))
        (t (ereport "42883" "operator does not exist for ~a and ~a" left-type right-type)))))
  (when (mixed-datetime-comparison-p (expr-type left) (expr-type right))
    (when preserve-mixed-datetime-p
      (return-from analyze-comparison-operands (list left right)))
    (let ((type (cond ((or (eq (expr-type left) :timestamptz) (eq (expr-type right) :timestamptz)) :timestamptz)
                      (t :timestamp))))
      (unless (eq (expr-type left) type) (setf left (list :cast left :type type :typmod -1)))
      (unless (eq (expr-type right) type) (setf right (list :cast right :type type :typmod -1)))))
  (when (or (member (expr-type left) '(:float4 :float8))
            (member (expr-type right) '(:float4 :float8)))
    (let ((type (if (and (eq (expr-type left) :float4) (eq (expr-type right) :float4)) :float4 :float8)))
      (unless (and (member (expr-type left) '(:int2 :int4 :int8 :numeric :float4 :float8))
                   (member (expr-type right) '(:int2 :int4 :int8 :numeric :float4 :float8)))
        (ereport "42883" "operator does not exist for ~a and ~a" (expr-type left) (expr-type right)))
      (unless (eq (expr-type left) type) (setf left (list :cast left :type type :typmod -1)))
      (unless (eq (expr-type right) type) (setf right (list :cast right :type type :typmod -1)))))
  (when (and (not (eq (expr-type left) (expr-type right)))
             (member (expr-type left) '(:bit :varbit))
             (member (expr-type right) '(:bit :varbit)))
    (return-from analyze-comparison-operands
      (list (coerce-common-expression left :varbit) (coerce-common-expression right :varbit))))
  (let ((left-type (expr-type left)) (right-type (expr-type right)))
    (when (and (not (eq left-type right-type))
               (or (eq left-type :oidvector) (eq right-type :oidvector)))
      (report-operator-resolution-error operator (list left right)))
    (when (or (eq left-type :json) (eq right-type :json))
      (ereport "42883" "operator does not exist for json"))
    (unless (or (eq left-type right-type)
                (and (member left-type '(:int2 :int4 :int8 :numeric)) (member right-type '(:int2 :int4 :int8 :numeric)))
                (and (member left-type '(:text :varchar :name))
                     (member right-type '(:text :varchar :name))))
      (ereport "42883" "operator does not exist for ~a and ~a" left-type right-type)))
  (list left right))

(defun resolve-in-list-parameters (raw-left left raw-items items scope)
  "Resolve bare IN operands after grouping right-hand expressions without columns."
  (let* ((nonvars (remove-if (lambda (item) (and item (expression-contains-column-p item))) items))
         (common-type (when (cdr nonvars)
                        (in-list-common-type (remove nil (cons left nonvars)))))
         (resolved-left (or left (when common-type
                                   (resolve-deferred-query-parameter raw-left common-type scope)))))
    (values
     (loop for raw in raw-items
           for item in items
           for grouped-p = (and common-type (not (and item (expression-contains-column-p item))))
           collect
           (progn
             (unless (or left common-type)
               (let ((type (comparison-parameter-type item)))
                 (unless type (report-unresolved-query-parameter (second (query-parameter-under-collation raw-left))))
                 (setf resolved-left (resolve-deferred-query-parameter raw-left type scope))))
             (or item
                 (let ((type (if grouped-p common-type (comparison-parameter-type left))))
                   (unless type (report-unresolved-query-parameter (second (query-parameter-under-collation raw))))
                   (resolve-deferred-query-parameter raw type scope)))))
     resolved-left)))

(defun analyze-in-expression (expr table)
  "Match C transformAExprIn grouping, common types, and per-comparison coercion."
  (let* ((raw-left (second expr))
         (raw-items (third expr))
         (left (analyze-common-type-input raw-left table t))
         (items (mapcar (lambda (item) (analyze-common-type-input item table t)) raw-items)))
    (when (or (null left) (member nil items))
      (multiple-value-setq (items left)
        (resolve-in-list-parameters raw-left left raw-items items table)))
    (when (fourth expr)
      (let ((acl-peer (find :aclitem items :key #'expr-type)))
        (when (or acl-peer (eq (expr-type left) :aclitem))
          (report-operator-resolution-error "<>" (list left (or acl-peer (first items)))))))
    (let* ((nonvars (remove-if #'expression-contains-column-p items))
           (vars (remove-if-not #'expression-contains-column-p items))
           (array (when (> (length nonvars) 1)
                    (coerce-in-operands (cons left nonvars))))
           (comparisons (mapcar (lambda (item) (analyze-comparison-operands left item "=" t))
                                (if array vars items))))
      (list :in left items (fourth expr) :type :bool :typmod -1
            :array-left (first array) :array-items (rest array)
            :comparisons comparisons))))

(defun map-analyzed-in-operands (function expression)
  "Copy an analyzed IN expression and map its scalar and comparison operands."
  (let ((copy (copy-list expression))
        (options (cddddr expression)))
    (setf (second copy) (funcall function (second expression))
          (third copy) (mapcar function (third expression))
          (getf (cddddr copy) :array-left)
          (when (getf options :array-left)
            (funcall function (getf options :array-left)))
          (getf (cddddr copy) :array-items)
          (mapcar function (getf options :array-items))
          (getf (cddddr copy) :comparisons)
          (mapcar (lambda (pair) (mapcar function pair))
                  (getf options :comparisons)))
    copy))

(defun analyze-comparison-inputs (left right scope type-selector &key left-type right-type)
  "Analyze comparison operands in caller order and resolve bare parameters."
  (let* ((left-unknown-p (and *query-parameter-types* (untyped-query-parameter-occurrence-p left)))
         (left-value (unless left-unknown-p (analyze-expr left scope)))
         (right-unknown-p (and *query-parameter-types* (untyped-query-parameter-occurrence-p right)))
         (right-value (unless right-unknown-p (analyze-expr right scope))))
    (when left-unknown-p
      (let ((type (or left-type (funcall type-selector right-value))))
        (unless type (report-unresolved-query-parameter (second (query-parameter-under-collation left))))
        (setf left-value (resolve-deferred-query-parameter left type scope))))
    (when right-unknown-p
      (let ((type (or right-type (funcall type-selector left-value))))
        (unless type (report-unresolved-query-parameter (second (query-parameter-under-collation right))))
        (setf right-value (resolve-deferred-query-parameter right type scope))))
    (values left-value right-value)))

(defun pattern-operand-type (operator peer)
  (if (and (like-operator-p operator) (not (find #\* operator))
           peer (eq (expr-type peer) :bytea))
      :bytea
      :text))

(defun coerce-pattern-operands (operator a b)
  (let ((type (if (eq (pattern-operand-type operator a) :bytea) :bytea
                  (pattern-operand-type operator b))))
    (unless (every (lambda (value) (or (in-unknown-constant-p value)
                                       (sql-implicit-coercion-p (expr-type value) type)))
                   (list a b))
      (report-operator-resolution-error operator (list a b)))
    (list (coerce-common-expression a type) (coerce-common-expression b type))))

(defun analyze-pattern-comparison (operator left right scope)
  (multiple-value-bind (a b)
      (analyze-comparison-inputs left right scope
                                 (lambda (peer) (pattern-operand-type operator peer)))
    (make-collation-aware-comparison operator (coerce-pattern-operands operator a b) a b)))

(defun analyze-row-fields (constructor scope &optional defer-parameters-p)
  "Expand qualified stars and analyze fields without imposing a type on bare parameters.
Row comparison callers use DEFER-PARAMETERS-P to resolve those fields against
their corresponding operands."
  (let ((fields
          (loop for field in (second constructor)
                if (eq (first field) :whole-row)
                  append (mapcar (lambda (target) (getf target :expr))
                                 (qualified-star-targets (second field) scope))
                else
                  collect (if defer-parameters-p
                              (or (analyze-common-type-input field scope t) field)
                              (analyze-type-neutral-expression field scope)))))
    (when (> (length fields) 1664)
      (ereport "54011" "ROW expressions can have at most 1664 entries"))
    fields))

(defun analyze-row-comparison-fields (operator left right scope)
  "Analyze both constructors before resolving each pair's operator and types."
  (let ((left-fields (analyze-row-fields left scope t))
        (right-fields (analyze-row-fields right scope t)))
    (unless (= (length left-fields) (length right-fields))
      (ereport "42601" "unequal number of entries in row expressions"))
    (unless (or left-fields (distinctness-operator-p operator))
      (ereport "0A000" "cannot compare rows of zero length"))
    (flet ((deferred-p (field)
             ;; Analyzed fields carry the collation as metadata. Only a
             ;; deferred raw field can still have a COLLATE wrapper.
             (or (eq (first field) :collate)
                 (and (eq (first field) :parameter) (null (cddr field))))))
      (loop for left-field in left-fields for right-field in right-fields
            collect (let* ((right-deferred-p (deferred-p right-field))
                           (left (if (deferred-p left-field)
                                     (resolve-deferred-query-parameter
                                      left-field
                                      (comparison-parameter-type (unless right-deferred-p right-field))
                                      scope)
                                     left-field))
                           (right (if right-deferred-p
                                      (resolve-deferred-query-parameter
                                       right-field (comparison-parameter-type left) scope)
                                      right-field))
                           (operands (analyze-comparison-operands
                                      left right (if (distinctness-operator-p operator) "=" operator) t)))
                      (list operands (eql (scalar-comparison-collation left right operands) 0)))))))

(defun analyze-row-equality (operator left right scope)
  (let* ((conjunction-p (string= operator "="))
         (not-distinct-p (string= operator "IS NOT DISTINCT FROM"))
         (field-operator (if not-distinct-p "IS DISTINCT FROM" operator))
         (result nil))
    (dolist (field (analyze-row-comparison-fields operator left right scope))
      (destructuring-bind ((left right) indeterminate-p) field
        (let ((test (list (if indeterminate-p :indeterminate-comparison :binop)
                          field-operator left right :type :bool :typmod -1)))
          (setf result (if result
                           (list (if conjunction-p :and :or) result test :type :bool :typmod -1)
                           test)))))
    (let ((result (or result (list :bool nil :type :bool :typmod -1))))
      (if not-distinct-p
          (list :not result :type :bool :typmod -1)
          result))))

(defun make-collation-aware-comparison (operator operands left right)
  "Keep an indeterminate comparison out of index and join-key rewrites."
  (let* ((oid (scalar-comparison-collation left right operands))
         (tag (if (eql oid 0) :indeterminate-comparison :binop)))
    (list tag operator (first operands) (second operands) :type :bool :typmod -1)))

(defun analyze-row-order-comparison (operator left right scope)
  (let* ((fields (analyze-row-comparison-fields operator left right scope))
         (result (list :row-order operator (mapcar #'caar fields) (mapcar #'cadar fields)
                       :type :bool :typmod -1)))
    (when (some #'second fields)
      (nconc result (list :indeterminate-fields (mapcar #'second fields))))
    result))
