;;;; Scan descriptors, comparison proofs and bounds shared by planning and execution.

(in-package #:pg)

(defstruct select-scan-path
  (kind :seq-scan)
  index
  qual
  key
  parameter-expr
  range
  selectivity merge hash-build-bytes)

(defstruct select-index-range lower upper equality-count runtime-terms page-fraction ordered-p backward-p (loop-count 1))

(defun where-conjuncts (where)
  "Return WHERE's top-level AND terms in source order."
  (if (and where (eq (first where) :and))
      (append (where-conjuncts (second where))
              (where-conjuncts (third where)))
      (if where (list where) nil)))

(defconstant +select-index-tid-bytes+ 6)

(defconstant +select-index-tid-chunk-size+ 256)

(defconstant +select-index-tid-chunk-bytes+
  (* +select-index-tid-chunk-size+ +select-index-tid-bytes+))

(defun indexable-equality-value-p (value type)
  "Check whether VALUE has a supported representation for an equality index probe."
  (and (not (eq value +null+))
       (case type
         ((:int2 :int4 :int8 :date :time :timestamp :timestamptz) (integerp value))
         ((:pg-lsn :xid8 :oid8) (typep value '(unsigned-byte 64)))
         (:numeric (sql-numeric-p value))
         (:interval (sql-interval-p value))
         (:bool (typep value 'boolean))
         (:uuid (sql-uuid-p value))
         (:inet (typep value 'sql-inet))
         ((:inet-array :pg-lsn-array :xid8-array :oid8-array)
          (and (sql-array-p value)
               (eq (sql-array-element-type-id value) (sql-array-element-type type))))
         (:timetz (sql-timetz-p value))
         (:float4 (typep value 'single-float))
         (:float8 (typep value 'double-float))
         ((:varchar :text :bit :varbit) (stringp value))
         (:bytea (typep value '(vector (unsigned-byte 8))))
         (:jsonb (sql-jsonb-p value))
         (t nil))))

(defun index-key-value-fits-p (value value-type index-type)
  (and (indexable-equality-value-p value index-type)
       (case index-type
         (:int2 (and (member value-type '(:int2 :int4 :int8)) (typep value '(signed-byte 16))))
         (:int4 (and (member value-type '(:int2 :int4 :int8)) (typep value '(signed-byte 32))))
         (:int8 (and (member value-type '(:int2 :int4 :int8)) (typep value '(signed-byte 64))))
         (:numeric (member value-type '(:int2 :int4 :int8 :numeric)))
         ((:bool :uuid :inet :inet-array :pg-lsn :xid8 :oid8 :pg-lsn-array :xid8-array :oid8-array :date :time :timestamp :timestamptz :float4 :float8 :bytea :interval :timetz :bit :varbit)
          (eq value-type index-type))
         ((:text :varchar) (member value-type '(:text :varchar)))
         (otherwise nil))))

(defun simple-equality-constant (expr)
  (case (first expr)
    (:const
     (values (second expr) t))
    (:cast
     ;; Explicit casts between integer types preserve the value only
     ;; when it fits. Never evaluate an overflowing cast during planning.
     (let ((value (second expr))
           (type (expr-type expr)))
       (when (and (eq (first value) :const)
                  (member type '(:int2 :int4 :int8))
                  (index-key-value-fits-p (second value) (expr-type value) type))
         (values (second value) t))))
    (:unary
     (let ((value (third expr)))
       (when (and (string= (second expr) "-")
                  (eq (first value) :const)
                  (integerp (second value)))
         ;; Costing can inspect a conjunct that execution short-circuits.
         ;; Leave overflow to the evaluator if it reaches this expression.
         (let ((type (expr-type expr)) (result (- (second value))))
           (when (index-key-value-fits-p result type type)
             (values result t))))))))

(defun equality-column-constant (qual)
  "Only use constants already in the column's units. Mixed datetime
bounds need the range planner's conversion, even for equality."
  (when (and (eq (first qual) :binop)
             (string= (second qual) "="))
    (let ((left (third qual))
          (right (fourth qual)))
      (when (mixed-datetime-comparison-p (expr-type left) (expr-type right))
        (return-from equality-column-constant nil))
      (multiple-value-bind (value constant-p)
          (simple-equality-constant right)
        (when (and (eq (first left) :col) constant-p)
          (return-from equality-column-constant
            (values (second left) value t))))
      (multiple-value-bind (value constant-p)
          (simple-equality-constant left)
        (when (and (eq (first right) :col) constant-p)
          (values (second right) value t))))))

(defun planner-column-reference (expression)
  "Expose a column through pinned identity calls without replacing the call."
  (loop while (and (consp expression) (eq (first expression) :func)
                   (getf (cdddr expression) :portal-inline-identity-p))
        for input = (first (third expression))
        do (unless (and (eq (expr-type expression) (expr-type input))
                        (eql (expr-collation expression) (expr-collation input)))
             (return-from planner-column-reference nil))
           (setf expression input))
  (when (and (consp expression) (eq (first expression) :col)) expression))

(defun equality-column-references (qual)
  "Return the two column references in a planner-visible equality."
  (when (and (consp qual) (eq (first qual) :binop) (equal (second qual) "="))
    (let ((left (planner-column-reference (third qual)))
          (right (planner-column-reference (fourth qual))))
      (when (and left right) (values left right t)))))

(defun mixed-datetime-index-pair-p (column-type input-type)
  (case column-type
    (:date (eq input-type :timestamp))
    (:timestamp (eq input-type :date))
    (:timestamptz (member input-type '(:date :timestamp)))))

(defun mixed-datetime-index-bound (column-type input-type operator value)
  "Translate a mixed datetime bound into the column's storage units."
  (when (integerp value)
    (if (eq column-type :date)
        (cond ((= value +int8-min+) (values operator (- #x80000000)))
              ((= value +int8-max+) (values operator #x7fffffff))
              (t (multiple-value-bind (days clock) (floor value +sql-microseconds-per-day+)
                   (cond ((zerop clock) (values operator days))
                         ((string= operator "<") (values "<=" days))
                         ((string= operator ">=") (values ">" days))
                         ((not (string= operator "=")) (values operator days))))))
        (multiple-value-bind (bound overflow)
            (sql-local-datetime-bound value input-type (eq column-type :timestamptz))
          (cond ((not overflow) (values operator bound))
                ((char= (char operator 0) #\<)
                 (values (if (plusp overflow) "<" "<=") bound))
                ((char= (char operator 0) #\>)
                 (values (if (plusp overflow) ">=" ">") bound)))))))

(defun index-comparison-constant (qual &optional local-datetime-range-p)
  "Return a column comparison with a constant or runtime probe, column first."
  (when (eq (first qual) :binop)
    (let* ((operator (second qual))
           (left (third qual))
           (right (fourth qual))
           (reverse (cdr (assoc operator '(("=" . "=") ("<" . ">") ("<=" . ">=")
                                           (">" . "<") (">=" . "<="))
                                :test #'string=))))
      (when reverse
        (when (and (not (eq (first left) :col)) (eq (first right) :col))
          (rotatef left right)
          (setf operator reverse))
        (when (eq (first left) :col)
          (let ((column-type (expr-type left))
                (value-type (expr-type right)))
            (multiple-value-bind (value literal-p) (simple-equality-constant right)
              (cond
                ((mixed-datetime-comparison-p column-type value-type)
                 (when (and local-datetime-range-p
                            (mixed-datetime-index-pair-p column-type value-type))
                   (cond
                     ((and literal-p (eq column-type :timestamptz))
                      ;; Session TimeZone is resolved when a scan opens.
                      (values (second left) operator value value-type right))
                     (literal-p
                      (multiple-value-bind (bound-operator bound-value)
                          (mixed-datetime-index-bound column-type value-type operator value)
                        (when bound-operator
                          (values (second left) bound-operator bound-value column-type))))
                     ((eq (first right) :parameter)
                      (values (second left) operator nil value-type right)))))
                (literal-p (values (second left) operator value value-type))
                ((or (eq (first right) :parameter)
                     (and (eq (first right) :outer-ref) (string= operator "=")))
                 (values (second left) operator nil value-type right))))))))))

(defun index-range-comparisons (conjuncts offset)
  (loop for qual in conjuncts
        append (multiple-value-bind (attnum operator value type parameter) (index-comparison-constant qual t)
                 (when attnum (list (list (- attnum offset) operator value type qual parameter))))))

(defun tighter-index-scan-bound (candidate bound direction)
  (if (or (null bound)
          (let ((order (* direction (key-compare (btree-scan-bound-prefix candidate)
                                                 (btree-scan-bound-prefix bound)))))
            (or (plusp order)
                (and (zerop order) (not (btree-scan-bound-inclusive-p candidate))))))
      candidate
      bound))

(defun index-scan-range-endpoints (comparisons prefix types)
  "Find the tightest endpoints for the first key after the equality prefix."
  (let ((lower nil) (upper nil))
    (loop for (nil operator value) in comparisons
          for bound = (make-btree-scan-bound
                       :prefix (encode-index-key (append prefix (list value)) types)
                       :inclusive-p (= (length operator) 2))
          do (if (string= operator ">" :end1 1)
                 (setf lower (tighter-index-scan-bound bound lower 1))
                 (setf upper (tighter-index-scan-bound bound upper -1))))
    (values lower upper)))

(defun index-parameter-width-fits-p (input-type type)
  "Every value of the parameter type must fit the encoded integer key."
  (case type
    (:int2 (eq input-type :int2))
    (:int4 (member input-type '(:int2 :int4)))
    (:int8 (member input-type '(:int2 :int4 :int8)))))

(defun index-comparison-usable-p (comparison type)
  (if (sixth comparison)
      (let ((input-type (fourth comparison)))
        ;; Every value in a narrower integer type fits the wider key.
        ;; Values of wider types can be outside the encoded key range.
        (case type
          ((:int2 :int4 :int8) (index-parameter-width-fits-p input-type type))
          ((:date :time :timestamp :timestamptz :numeric :float4 :float8
                  :bytea :interval :timetz :bool :uuid :inet :inet-array :pg-lsn :xid8 :oid8 :pg-lsn-array :xid8-array :oid8-array :text :varchar :bit :varbit)
           (or (eq input-type type) (mixed-datetime-index-pair-p type input-type)))))
      (index-key-value-fits-p (third comparison) (fourth comparison) type)))

(defun build-select-index-range (equalities endpoints types)
  (let* ((prefix (mapcar #'third equalities))
         (prefix-bound (when prefix
                         (make-btree-scan-bound :prefix (encode-index-key prefix types)))))
    (multiple-value-bind (lower upper) (index-scan-range-endpoints endpoints prefix types)
      (make-select-index-range
       :lower (or lower
                  (when upper
                    ;; A strict upper comparison excludes the physical NULL run.
                    (make-btree-scan-bound :prefix (encode-index-key (append prefix (list +null+)) types)
                                           :inclusive-p nil))
                  prefix-bound)
       :upper (or upper prefix-bound)
       :equality-count (length prefix)))))

(defun immutable-index-routine-call-p (routine arguments &key prove-omissions-p)
  "Recognize immutable calls and optionally prove unused slots during index analysis."
  (when routine
    (let ((declared-immutable-p (eq (pg-routine-volatility routine) :immutable)))
      (if (and declared-immutable-p (not prove-omissions-p))
          (values t 0)
          (multiple-value-bind (admitted-p omitted)
              (portal-inline-sql-routine-p routine arguments)
            (if admitted-p
                (values t omitted)
                (values declared-immutable-p 0)))))))

(defun index-expression-identical-p (stored query)
  "Compare stored routines by OID, arguments and types, ignoring call spelling."
  (labels ((mutable-call-p (node walk)
             (declare (ignore walk))
             (let ((oid (catalog-routine-call-oid node)))
               (when oid
                 (let ((routine (or (getf (cdddr node) :portal-inline-routine)
                                    (sql-stored-routine-by-oid oid))))
                   (not (immutable-index-routine-call-p routine (third node)))))))
           (invalid-omission-p (node walk)
             (declare (ignore walk))
             (let* ((oid (catalog-routine-call-oid node))
                    (binding (and oid (getf (cdddr node) :index-inline-omitted))))
               (and binding (not (current-index-inline-mask (sql-stored-routine-by-oid oid) node binding)))))
           (normalize (node)
             (if (atom node)
                 node
                 (let* ((copy (map-local-expression-operands #'normalize node))
                        (oid (catalog-routine-call-oid copy)))
                   (when oid
                     (setf (second copy) oid)
                     (remf (cdddr copy) :portal-inline-routine)
                     (remf (cdddr copy) :portal-unary-routine-evaluator)
                     (remf (cdddr copy) :portal-unary-routine-length-evaluator)
                     (remf (cdddr copy) :portal-inline-unused-arguments)
                     (remf (cdddr copy) :index-inline-omitted)
                     (remf (cdddr copy) :routine-signature)
                     (remf (cdddr copy) :routine-named-arguments))
                   copy))))
    (if (catalog-expression-uses-routine-p stored)
        (and (not (some-local-plan-expression #'invalid-omission-p stored))
             (not (some-local-plan-expression #'mutable-call-p query))
             (analyzed-expression-identical-p (normalize stored) (normalize query)))
        (analyzed-expression-identical-p stored query))))

(defun index-conjunct-implies-p (query predicate)
  "Recognize exact conjuncts and constant bounds on the same column."
  (or (index-expression-identical-p predicate query)
      (multiple-value-bind (query-attnum query-op query-value query-type parameter)
          (index-comparison-constant query)
        (when (and query-attnum (not parameter) (not (eq query-value +null+)))
          (cond ((and (eq (first predicate) :is-null) (third predicate)
                      (eq (first (second predicate)) :col))
                 (eql query-attnum (second (second predicate))))
                (t
                 (multiple-value-bind (attnum op value type predicate-parameter)
                     (index-comparison-constant predicate)
                   (when (and (eql attnum query-attnum) (not predicate-parameter)
                              (eq type query-type)
                              (member type '(:int2 :int4 :int8 :date :time :timestamp :timestamptz))
                              (integerp value) (integerp query-value))
                     (cond ((string= query-op "=") (eq t (sql-compare op query-value value)))
                           ((and (char= (char op 0) #\>) (char= (char query-op 0) #\>))
                            (or (> query-value value)
                                (and (= query-value value)
                                     (or (= (length query-op) 1) (= (length op) 2)))))
                           ((and (char= (char op 0) #\<) (char= (char query-op 0) #\<))
                            (or (< query-value value)
                                (and (= query-value value)
                                     (or (= (length query-op) 1) (= (length op) 2))))))))))))))

(defun index-predicate-implied-p (predicate conjuncts)
  "Prove each top-level AND term of a stored predicate from a query conjunct."
  (labels ((implied (term)
             (if (eq (first term) :and)
                 (and (implied (second term)) (implied (third term)))
                 (some (lambda (query) (index-conjunct-implies-p query term)) conjuncts))))
    (or (null predicate) (implied predicate))))

(defun index-only-capable-p (index)
  "Check the index metadata shared by path selection and scan startup.
Heap visibility still requires a registered snapshot and a live read lease."
  (and (btree-index-p index) (usable-plain-index-p index)
       (pg-index-relfilenode index)
       (member (pg-index-leaf-format index) '(:key-v1 :tuple-v1))))
