;;;; eval-expression.lisp -- Runtime expression evaluation and value origins.

(in-package #:pg)

(defun eval-in-expression (expr env)
  "Evaluate C-style array groups followed by short-circuit row comparisons."
  (let ((array-items (getf (nthcdr 4 expr) :array-items))
        (negated-p (fourth expr))
        (null-seen-p nil))
    (when array-items
      (let* ((left (eval-expr (getf (nthcdr 4 expr) :array-left) env))
             (result (if (every (lambda (item) (eq (first item) :const)) array-items)
                         (sql-in-value left array-items nil #'second)
                         (sql-in-value left (mapcar (lambda (item) (eval-expr item env)) array-items)
                                       nil))))
        (when (eq result t) (return-from eval-in-expression (not negated-p)))
        (when (eq result +null+) (setf null-seen-p t))))
    (dolist (comparison (getf (nthcdr 4 expr) :comparisons))
      (let ((result (sql-compare "=" (eval-expr (first comparison) env)
                                 (eval-expr (second comparison) env))))
        (when (eq result t) (return-from eval-in-expression (not negated-p)))
        (when (eq result +null+) (setf null-seen-p t))))
    (let ((result (if null-seen-p +null+ nil)))
      (if negated-p (sql-3val-not result) result))))

(defun eval-coalesce-expression (expression environment)
  "Evaluate left to right and stop at the first SQL non-NULL, including NIL or zero."
  (dolist (argument (second expression) +null+)
    (let ((value (eval-expr argument environment)))
      (unless (eq value +null+) (return value)))))

(defun eval-case-expression (expression environment)
  (dolist (branch (second expression))
    (when (eq (eval-expr (first branch) environment) t)
      (return-from eval-case-expression (eval-expr (second branch) environment))))
  (eval-expr (third expression) environment))

(defvar +subquery-frame-origins-key+ (gensym "SUBQUERY-FRAME-ORIGINS-"))

(defvar +subquery-frame-presence-key+ (gensym "SUBQUERY-FRAME-PRESENCE-"))

(defun make-subquery-parameter-frame (environment &key copy-p (capture-p t))
  ;; COPY-P detaches the environment; otherwise the frame borrows it.
  ;; Presence is always detached, or known empty when CAPTURE-P is false.
  (let ((frame (cons (if copy-p
                         (map 'vector #'copy-subquery-value environment)
                         environment)
                     (make-hash-table :test #'eq))))
    (setf (gethash +subquery-frame-presence-key+ (cdr frame))
          (if capture-p (copy-seq *query-row-presence*) #()))
    (when (and capture-p *datum-origin-capture*)
      (setf (gethash +subquery-frame-origins-key+ (cdr frame))
            (datum-origins-from-spill (datum-origins-for-spill *query-row-origins*))))
    frame))

(defun eval-outer-reference (expression &optional with-origin)
  ;; Both evaluation paths use the outer frame's origins and presence, rather
  ;; than the metadata of the row currently executing the subquery.
  (let* ((depth (second expression))
         (frame (nth (1- depth) *subquery-outer-frames*))
         (*subquery-outer-frames* (nthcdr depth *subquery-outer-frames*)))
    (unless frame (error "Missing outer query parameter frame"))
    (let ((*query-row-presence* (gethash +subquery-frame-presence-key+ (cdr frame)))
          (*query-row-origins* (gethash +subquery-frame-origins-key+ (cdr frame))))
      (if with-origin
          (eval-expr-with-origin (third expression) (car frame) *query-row-origins*)
          (eval-expr (third expression) (car frame))))))

(defun datum-origin-coercion-compatible-p (source-type source-typmod target-type target-typmod)
  "Match PostgreSQL's binary relabel and varchar/numeric typmod support rules."
  (cond ((and (member source-type '(:text :varchar)) (member target-type '(:text :varchar)))
         (or (eq target-type :text) (< target-typmod 0)
             (and (>= source-typmod 0) (<= source-typmod target-typmod))))
        ((and (eq source-type :numeric) (eq target-type :numeric))
         (or (< target-typmod 4)
             (and (>= source-typmod 4)
                  (multiple-value-bind (source-precision source-scale)
                      (sql-numeric-typmod-components source-typmod)
                    (multiple-value-bind (target-precision target-scale)
                        (sql-numeric-typmod-components target-typmod)
                      (and (= source-scale target-scale) (<= source-precision target-precision)))))))
        (t (and (eq source-type target-type) (= source-typmod target-typmod)))))

(defun eval-expr-with-origin (expression environment origins)
  "Evaluate once, returning a logical value and any preserved physical origin.
Direct column and scalar subquery references, compatible relabels and casts,
and the selected CASE or COALESCE branch retain origin. Other computations clear it."
  (case (first expression)
    (:col
     (let ((value (eval-expr expression environment))
           (slot (1- (second expression))))
       (values value (and origins (< -1 slot (length origins))
                          (not (eq value +null+)) (aref origins slot)))))
    (:cast
     (let ((argument (second expression)))
       (multiple-value-bind (raw origin) (eval-expr-with-origin argument environment origins)
         (let* ((type (expr-type expression))
                (typmod (expr-typmod expression))
                (value (sql-cast-value raw (expr-type argument) type typmod))
                (column (and origin (make-pg-column :type type :typmod typmod))))
           (values value
                   (and origin
                        (datum-origin-coercion-compatible-p (expr-type argument) (expr-typmod argument) type typmod)
                        (equalp (aref (nth-value 2 (heap-tuple-layout (vector raw) (vector column))) 0)
                                (aref (nth-value 2 (heap-tuple-layout (vector value) (vector column))) 0))
                        origin))))))
    (:subplan
     (let ((*query-row-origins* origins))
       (eval-subquery-expression (second expression) environment)))
    (:outer-ref (eval-outer-reference expression t))
    (:join-coalesce
     (multiple-value-bind (value origin) (eval-expr-with-origin (second expression) environment origins)
       (if (eq value +null+)
           (eval-expr-with-origin (third expression) environment origins)
           (values value origin))))
    (:join-relabel
     (eval-expr-with-origin (second expression) environment origins))
    (:coalesce
     (dolist (argument (second expression) (values +null+ nil))
       (multiple-value-bind (value origin) (eval-expr-with-origin argument environment origins)
         (unless (eq value +null+) (return (values value origin))))))
    (:case
        (dolist (branch (second expression))
          (when (eq (eval-expr (first branch) environment) t)
            (return-from eval-expr-with-origin
              (eval-expr-with-origin (second branch) environment origins))))
      (eval-expr-with-origin (third expression) environment origins))
    (otherwise (values (eval-expr expression environment) nil))))

(defun eval-any-expression (expression environment)
  "Match C ScalarArrayOp's ANY/ALL identity, short circuit and NULL semantics."
  (let ((operator (second expression))
        (left (eval-expr (third expression) environment))
        (array (eval-expr (fourth expression) environment))
        (all-p (eq (first expression) :all))
        (null-seen nil))
    (when (eq array +null+) (return-from eval-any-expression +null+))
    (when (sql-array-p array) (setf array (sql-array-elements array)))
    ;; Convert the complete array before comparison, as C's array input does:
    ;; a decisive first element cannot hide an invalid later input value.
    (setf array (map 'vector
                     (lambda (element)
                       (sql-cast-value element (getf (nthcdr 4 expression) :element-source)
                                       (getf (nthcdr 4 expression) :element-target) -1))
                     array))
    (loop for value across array
          for result = (if (regex-operator-p operator)
                           (sql-regex-operator operator left value)
                           (sql-compare operator left value))
          do (when (eq result (not all-p)) (return-from eval-any-expression result))
             (when (eq result +null+) (setf null-seen t)))
    (if null-seen +null+ all-p)))

(defun eval-array-constructor (expression environment)
  (let* ((values (map 'vector (lambda (argument) (eval-expr argument environment))
                      (second expression)))
         (element-type (sql-array-element-type (expr-type expression))))
    (if (getf (cddr expression) :multidims)
        (let ((shape nil) (bounds nil) (nonempty nil) (empty nil))
          (loop for value across values do
            (when (and (not nonempty) (sql-array-p value)
                       (>= (length (sql-array-dimensions value)) 6))
              (ereport "54000" "number of array dimensions exceeds the maximum allowed"))
            (if (or (eq value +null+) (null (sql-array-dimensions value)))
                (setf empty t)
                (if nonempty
                    (unless (and (equal shape (sql-array-dimensions value))
                                 (equal bounds (sql-array-lower-bounds value)))
                      (ereport "2202E" "multidimensional arrays must have array expressions with matching dimensions"))
                    (setf nonempty t shape (sql-array-dimensions value)
                          bounds (sql-array-lower-bounds value)))))
          (when (and empty nonempty)
            (ereport "2202E" "multidimensional arrays must have array expressions with matching dimensions"))
          (if nonempty
              (make-sql-array :element-type-id element-type
                              :elements (apply #'concatenate 'vector (map 'list #'sql-array-elements values))
                              :dimensions (cons (length values) shape) :lower-bounds (cons 1 bounds))
              (make-sql-array :element-type-id element-type :elements #() :dimensions nil :lower-bounds nil)))
        (make-sql-array :element-type-id element-type :elements values
                        :dimensions (and (plusp (length values)) (list (length values)))
                        :lower-bounds (and (plusp (length values)) (list 1))))))

(defun sql-array-length (array dimension)
  "Return the requested dimension length, preserving int2vector's single dimension."
  (if (sql-array-p array)
      (let ((dimensions (sql-array-dimensions array)))
        (if (<= 1 dimension (length dimensions))
            (nth (1- dimension) dimensions)
            +null+))
      (if (= dimension 1) (length array) +null+)))

(defun sql-array-lower (array dimension)
  "Return the requested lower bound or SQL NULL for an absent dimension."
  (if (sql-array-p array)
      (let ((bounds (sql-array-lower-bounds array)))
        (if (<= 1 dimension (length bounds)) (nth (1- dimension) bounds) +null+))
      (if (= dimension 1) 0 +null+)))

(defun sql-array-upper (array dimension)
  "Return the requested upper bound, including lower minus one for an empty dimension."
  (let ((lower (sql-array-lower array dimension)))
    (if (eq lower +null+) +null+
        (+ lower (sql-array-length array dimension) -1))))

(defun eval-array-length (expression environment)
  "Evaluate the array-length node retained in stored expressions."
  (sql-strict-let ((array (eval-expr (second expression) environment))
                   (dimension (eval-expr (third expression) environment)))
    (sql-array-length array dimension)))

(defun sql-random-numeric (minimum maximum)
  (when (sql-numeric-special-p minimum)
    (ereport "22023" "lower bound cannot be ~a" (if (eq minimum :numeric-nan) "NaN" "infinity")))
  (when (sql-numeric-special-p maximum)
    (ereport "22023" "upper bound cannot be ~a" (if (eq maximum :numeric-nan) "NaN" "infinity")))
  (let* ((scale (max (sql-numeric-scale minimum) (sql-numeric-scale maximum)))
         (factor (expt 10 scale))
         (low (* factor (sql-numeric-rational minimum)))
         (high (* factor (sql-numeric-rational maximum)))
         (range (- high low)))
    (when (minusp range) (ereport "22023" "lower bound must be less than or equal to upper bound"))
    (when (zerop range) (return-from sql-random-numeric (make-sql-decimal low scale)))
    (let* ((padding (expt 10 (mod (- scale) 4)))
           (limit (* range padding))
           (digits (loop for n = limit then (floor n 10000) count t while (>= n 10000)))
           (prefix-count (min digits 4))
           (suffix-count (- digits prefix-count))
           (prefix (floor limit (expt 10000 suffix-count)))
           (whole (- digits (if (= padding 1) 0 1))))
      (loop
        for result = (if (and (zerop suffix-count) (/= padding 1))
                         (* padding (sql-prng-range 0 (floor prefix padding)))
                         (sql-prng-range 0 prefix))
        do (let ((i prefix-count))
             (loop while (< i (- whole 3))
                   do (let ((v (sql-prng-range 0 (1- (expt 10000 4)))))
                        (dotimes (j 4)
                          (multiple-value-bind (q digit) (floor v 10000)
                            (setf result (+ (* result 10000) digit) v q))))
                      (incf i 4))
             (loop while (< i whole) do
               (setf result (+ (* result 10000) (sql-prng-range 0 9999))) (incf i))
             (when (< i digits)
               (setf result (+ (* result 10000) (* padding (sql-prng-range 0 (1- (/ 10000 padding))))))))
        when (<= result limit) return (make-sql-decimal (+ low (/ result padding)) scale)))))

(defun sql-setseed (seed)
  (unless (and (not (sb-ext:float-nan-p seed)) (<= -1d0 seed) (<= seed 1d0))
    (ereport "22023" "setseed parameter ~a is out of allowed range [-1,1]"
             (sql-float-output seed :float8 -9)))
  (sql-prng-seed (truncate (* (1- (ash 1 52)) seed)))
  nil)

(defun sql-random-float ()
  (scale-float (float (ash (sql-prng-next) -12) 1d0) -52))

(defun sql-random-integer (minimum maximum)
  (when (> minimum maximum)
    (ereport "22023" "lower bound must be less than or equal to upper bound"))
  (sql-prng-range minimum maximum))

(defun sql-byte-bit-operation (value index input-type bit-p set-p new-value)
  "Apply the C bytea or bit indexing and copy-on-write semantics."
  (let ((limit (if (and bit-p (eq input-type :bytea)) (* 8 (length value)) (length value))))
    (unless (<= 0 index (1- limit))
      (if (eq input-type :bit)
          (ereport "2202E" "bit index ~d out of valid range (0..~d)" index (1- limit))
          (ereport "2202E" "index ~d out of valid range, 0..~d" index (1- limit))))
    (when (and set-p bit-p (not (member new-value '(0 1))))
      (ereport "22023" "new bit must be 0 or 1"))
    (if (eq input-type :bit)
        (if set-p
            (let ((copy (copy-seq value)))
              (setf (char copy index) (if (zerop new-value) #\0 #\1))
              copy)
            (if (char= (char value index) #\1) 1 0))
        (let* ((byte-index (if bit-p (floor index 8) index))
               (byte (aref value byte-index))
               (bit (and bit-p (mod index 8))))
          (if set-p
              (let ((copy (copy-seq value)))
                (setf (aref copy byte-index)
                      (if bit-p
                          (if (zerop new-value) (logandc2 byte (ash 1 bit))
                              (logior byte (ash 1 bit)))
                          (logand new-value 255)))
                copy)
              (if bit-p (if (logbitp bit byte) 1 0) byte))))))

(defun sql-get-byte (value index)
  (sql-byte-bit-operation value index :bytea nil nil nil))

(defun sql-set-byte (value index new-value)
  (sql-byte-bit-operation value index :bytea nil t new-value))

(defun sql-bytea-get-bit (value index)
  (sql-byte-bit-operation value index :bytea t nil nil))

(defun sql-bytea-set-bit (value index bit)
  (sql-byte-bit-operation value index :bytea t t bit))

(defun sql-bit-get-bit (value index)
  (sql-byte-bit-operation value index :bit t nil nil))

(defun sql-bit-set-bit (value index bit)
  (sql-byte-bit-operation value index :bit t t bit))

(defun sql-integer-abs (input type)
  (let ((value (abs input)))
    (when (and (eq type :int8) (> value +int8-max+))
      (ereport "22003" "bigint out of range"))
    (sql-cast-value value type type -1)))

(defun sql-integer-bitwise (op l r type)
  "Evaluate bitwise operators on already coerced, non-NULL integer operands.
C's signed shifts can be undefined or implementation-defined. Match the x86
behavior used by the C peer: mask the count, promote int2 to 32 bits, then
truncate and interpret the result at TYPE's signed width."
  (let* ((bits (ecase type (:int2 16) (:int4 32) (:int8 64)))
         (shift-bits (if (= bits 16) 32 bits))
         (raw (cond ((string= op "&") (logand l r))
                    ((string= op "|") (logior l r))
                    ((string= op "#") (logxor l r))
                    ((string= op "<<") (ash l (mod r shift-bits)))
                    (t (ash l (- (mod r shift-bits))))))
         (unsigned (ldb (byte bits 0) raw)))
    (if (logbitp (1- bits) unsigned) (- unsigned (ash 1 bits)) unsigned)))

(declaim (ftype function sql-to-jsonb))

(defun eval-binop-expression (expr env)
  (let ((op (second expr))
        (l (eval-expr (third expr) env))
        (r (eval-expr (fourth expr) env)))
    (if (member op '("=" "<>" "<" "<=" ">" ">=") :test #'string=)
        (sql-compare op l r)
        (let ((value (cond ((or (eq l +null+) (eq r +null+)) +null+)
                           ((regex-operator-p op) (sql-regex-operator op l r))
                           ((and (sql-array-p l) (member op '("@>" "<@" "&&") :test #'string=))
                            (sql-array-predicate op l r))
                           ((member op '("@>" "<@") :test #'string=)
                            (if (string= op "@>") (sql-jsonb-contains-p l r)
                                (sql-jsonb-contains-p r l)))
                           ((string= op "?") (sql-jsonb-exists-p l r))
                           ((member op '("?|" "?&") :test #'string=)
                            (sql-jsonb-exists-keys-p
                             l (if (sql-array-p r) (sql-array-elements r) r)
                             (string= op "?&")))
                           ((string= op "#-") (sql-jsonb-delete-path l r))
                           ((and (string= op "-") (eq (expr-type (third expr)) :jsonb))
                            (sql-jsonb-delete l r (case (expr-type (fourth expr))
                                                    (:int4 :index) (:text-array :keys) (otherwise :key))))
                           ((member op '("#>" "#>>") :test #'string=)
                            (sql-json-path-extract
                             l (if (sql-array-p r) (sql-array-elements r) r)
                             (eq (expr-type (third expr)) :jsonb)
                             (string= op "#>>")))
                           ((member op '("->" "->>") :test #'string=)
                            (if (eq (expr-type (third expr)) :json)
                                (sql-json-extract l r (string= op "->>"))
                                (sql-jsonb-extract l r (string= op "->>"))))
                           ((or (member (expr-type (third expr)) '(:time :timestamp :timestamptz :interval))
                                (member (expr-type (fourth expr)) '(:time :timestamp :timestamptz :interval)))
                            (sql-temporal-arithmetic op l r (expr-type (third expr)) (expr-type (fourth expr))
                                                     (when (or (eq (expr-type (third expr)) :timestamptz)
                                                               (eq (expr-type (fourth expr)) :timestamptz))
                                                       (sql-session-timezone))))
                           ((or (eq (expr-type (third expr)) :date) (eq (expr-type (fourth expr)) :date))
                            (sql-date-arithmetic op l r (expr-type (third expr)) (expr-type (fourth expr))))
                           ((member op '("&" "|" "#" "<<" ">>") :test #'string=)
                            (sql-integer-bitwise op l r (expr-type expr)))
                           ((string= op "^")
                            (if (eq (expr-type expr) :numeric)
                                (sql-numeric-power l r) (sql-float-power l r)))
                           ((eq (expr-type expr) :numeric) (sql-numeric-arithmetic op l r))
                           ((member (expr-type expr) '(:float4 :float8)) (sql-float-arithmetic op l r))
                           (t (sql-arith op l r)))))
          (if (member (expr-type expr) '(:int2 :int4 :int8))
              (sql-cast-value value (expr-type expr) (expr-type expr) -1) value)))))

(defun eval-whole-row-expression (expression environment)
  ;; A missing outer-join source is SQL NULL, even when a present source could
  ;; produce an all-NULL or zero-field record.  Unknown presence is an error.
  (unless (simple-vector-p *query-row-presence*)
    (ereport "XX000" "whole-row evaluation requires source presence metadata"))
  (if (find (second expression) *query-row-presence* :test #'eql)
      (make-sql-record
       :fields (getf (cdddr expression) :fields)
       :values (map 'vector (lambda (field) (eval-expr field environment))
                    (third expression)))
      +null+))

(defun eval-null-test (expression environment)
  ;; Row NULL tests inspect immediate fields only, not fields of nested rows.
  (let ((value (eval-expr (second expression) environment))
        (negated-p (third expression)))
    (cond
      ((eq value +null+) (not negated-p))
      ((sql-record-p value)
       (every (lambda (field)
                (if negated-p (not (eq field +null+)) (eq field +null+)))
              (sql-record-values value)))
      (t (not (null negated-p))))))

(defun eval-expr (expr env)
  (case (first expr)
    (:parameter (query-parameter-slot (second expr) *query-parameter-values*))
    (:subplan (eval-subquery-expression (second expr) env))
    (:assignment (eval-subquery-assignment expr env))
    (:subquery-output *subquery-output-value*)
    (:outer-ref (eval-outer-reference expr))
    ((:const :scalar-array-const) (second expr))
    (:coalesce (eval-coalesce-expression expr env))
    (:case (eval-case-expression expr env))
    ((:any :all) (eval-any-expression expr env))
    (:array-length (eval-array-length expr env))
    (:cast (sql-cast-value (eval-expr (second expr) env)
                           (expr-type (second expr)) (expr-type expr) (expr-typmod expr)))
    (:bool (second expr))
    (:whole-row (eval-whole-row-expression expr env))
    (:array (eval-array-constructor expr env))
    (:array-subscript (eval-array-subscript expr env))
    (:array-slice (eval-array-slice expr env))
    (:array-assign (eval-array-assignment expr env))
    (:array-slice-assign (eval-array-slice-assignment expr env))
    (:record-field
     (let ((record (eval-expr (second expr) env)))
       (if (eq record +null+) +null+ (aref (sql-record-values record) (third expr)))))
    (:col
     (unless env
       (ereport "42703" "column does not exist in this context"))
     (aref env (1- (second expr))))
    (:join-coalesce
     (let ((left (eval-expr (second expr) env)))
       (if (eq left +null+)
           (eval-expr (third expr) env)
           left)))
    (:join-relabel
     (eval-expr (second expr) env))
    (:concat
     (sql-strict-let ((left (eval-expr (second expr) env))
                      (right (eval-expr (third expr) env)))
       (case (expr-type expr)
         (:bytea (sql-bytea-concat left right))
         (:jsonb (sql-jsonb-concat left right))
         (otherwise (concatenate 'string left right)))))
    (:binop (eval-binop-expression expr env))
    (:unary
     (sql-strict-let ((value (eval-expr (third expr) env)))
       (cond
         ((string= (second expr) "~") (lognot value))
         ((member (second expr) '("@" "|/" "||/") :test #'string=)
          (eval-func (cond ((string= (second expr) "@") "abs")
                           ((string= (second expr) "|/") "sqrt")
                           (t "cbrt"))
                     (list value) (third expr)))
         ((string= (second expr) "-")
          (let ((result (cond ((sql-interval-p value) (sql-interval-add (make-sql-interval 0 0 0) value t))
                              ((sql-numeric-p value) (sql-numeric-negate value))
                              (t (- value)))))
            (if (member (expr-type expr) '(:int2 :int4 :int8))
                (sql-cast-value result (expr-type expr) (expr-type expr) -1) result)))
         (t (ereport "42883" "unsupported unary operator ~a"
                     (second expr))))))
    (:and
     (let ((left (eval-expr (second expr) env)))
       (if (null left) nil
           (sql-3val-and left (eval-expr (third expr) env)))))
    (:or
     (let ((left (eval-expr (second expr) env)))
       (if (eq left t) t
           (sql-3val-or left (eval-expr (third expr) env)))))
    (:not (sql-3val-not (eval-expr (second expr) env)))
    (:in (eval-in-expression expr env))
    (:is-null (eval-null-test expr env))
    (:is-bool
     (let ((v (eval-expr (second expr) env))
           (want (fourth expr))
           (neg (third expr)))
       (let ((result (cond ((eq v +null+) nil)
                           ((eq v t) (eq want t))
                           (t (eq want nil)))))
         (if neg (not result) result))))
    (:func
     (let ((slice (assoc expr *toast-slice-current* :test #'eq)))
       (when (and slice (eq env (fourth (cdr slice))))
         (let ((mode (toast-length-mode expr)))
           (return-from eval-expr
             (if mode
                 (eval-toast-length mode (cdr slice))
                 (eval-toast-substring (third expr) (cdr slice) (expr-type expr)))))))
     (let ((arguments (mapcar (lambda (argument) (eval-expr argument env)) (third expr))))
       (eval-func (second expr) arguments (first (third expr)) expr)))
    (t
     (ereport "XX000" "cannot evaluate expression ~a" expr))))
