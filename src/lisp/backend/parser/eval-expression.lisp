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
      (let ((result (eval-typed-sql-comparison "=" (eval-expr (first comparison) env)
                                               (eval-expr (second comparison) env)
                                               (first comparison) (second comparison))))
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
            (when *query-row-origins*
              (map 'vector #'copy-owned-datum-origin *query-row-origins*))))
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
       (eval-sublink-result expression environment)))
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
    (:simple-case
     (let ((*simple-case-value* (eval-expr (second expression) environment)))
       (eval-expr-with-origin (third expression) environment origins)))
    (:case
        (dolist (branch (second expression))
          (when (eq (eval-expr (first branch) environment) t)
            (return-from eval-expr-with-origin
              (eval-expr-with-origin (second branch) environment origins))))
      (eval-expr-with-origin (third expression) environment origins))
    (otherwise (values (eval-expr expression environment) nil))))

(defun report-indeterminate-comparison-collation (operator)
  (ereport "42P22" "could not determine which collation to use for ~a"
           (cond ((member operator '("~~" "!~~") :test #'string=) "LIKE")
                 ((member operator '("~~*" "!~~*") :test #'string=) "ILIKE")
                 ((member operator '("~" "!~" "~*" "!~*") :test #'string=) "regular expression")
                 (t "string comparison"))
           :hint "Use the COLLATE clause to set the collation explicitly."))

(defun eval-any-expression (expression environment)
  "Match C ScalarArrayOp's ANY/ALL identity, short circuit and NULL semantics."
  (let* ((operator (second expression))
         (left (eval-expr (third expression) environment))
         (array (eval-expr (fourth expression) environment))
         (all-p (eq (first expression) :all))
         (indeterminate-p (getf (cddddr expression) :indeterminate-collation-p))
         (left-type (expr-type (third expression)))
         (element-type (getf (cddddr expression) :element-target))
         (mixed-datetime-p (mixed-datetime-comparison-p left-type element-type))
         (null-seen nil))
    (when (eq array +null+) (return-from eval-any-expression +null+))
    (when (sql-array-p array) (setf array (sql-array-elements array)))
    ;; Convert the complete array before comparison, as C's array input does:
    ;; a decisive first element cannot hide an invalid later input value.
    (unless mixed-datetime-p
      (setf array (map 'vector
                       (lambda (element)
                         (sql-cast-value element (getf (cddddr expression) :element-source)
                                         element-type -1))
                       array)))
    (loop for value across array
          for result = (progn
                         (when (and indeterminate-p (not (or (eq left +null+) (eq value +null+))))
                           (report-indeterminate-comparison-collation (second expression)))
                         (if mixed-datetime-p
                             (sql-strict-let ((a left) (b value))
                               (sql-compare operator
                                            (sql-mixed-datetime-compare a b left-type element-type)
                                            0))
                             (sql-compare operator left value)))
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

(defun sql-array-dims (array)
  "Render bounds even when they are one-based. Catalog vectors are zero-based."
  (if (sql-array-p array)
      (let ((dimensions (sql-array-dimensions array)))
        (if dimensions
            (with-output-to-string (output)
              (loop for low in (sql-array-lower-bounds array)
                    for length in dimensions
                    do (format output "[~d:~d]" low (+ low length -1))))
            +null+))
      (format nil "[0:~d]" (1- (length array)))))

(defun sql-array-ndims (array)
  (if (sql-array-p array)
      (let ((rank (length (sql-array-dimensions array))))
        (if (plusp rank) rank +null+))
      1))

(defun sql-array-cardinality (array)
  (length (if (sql-array-p array) (sql-array-elements array) array)))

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

(defun sql-random-integer (minimum maximum &optional negative-infinity)
  (when (> minimum maximum)
    (ereport "22023" "lower bound must be less than or equal to upper bound"))
  (when (and negative-infinity
             (or (= minimum negative-infinity)
                 (= maximum (lognot negative-infinity))))
    (ereport "22023" "lower and upper bounds must be finite"))
  (sql-prng-range minimum maximum))

(defun sql-random-date (minimum maximum)
  (sql-random-integer minimum maximum (- #x80000000)))

(defun sql-random-timestamp (minimum maximum)
  (sql-random-integer minimum maximum (- #x8000000000000000)))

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
  "ABS already produces an integer. Only the result width needs checking."
  (pg.sql-runtime:check-sql-integer-width (abs input) type))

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

(defun sql-like-escape (pattern escape)
  "Translate an explicit LIKE escape to the matcher's backslash convention."
  (when (> (length escape) 1)
    (ereport "22025" "invalid escape string"))
  (let* ((text-p (stringp pattern))
         (backslash (if text-p #\\ 92))
         (escape-character (unless (zerop (length escape)) (elt escape 0))))
    (if (eql escape-character backslash)
        pattern
        (let ((output (make-array (length pattern)
                                  :element-type (if text-p 'character '(unsigned-byte 8))
                                  :adjustable t :fill-pointer 0))
              (escaped-p nil))
          (loop for character across pattern
                do (cond (escaped-p
                          (vector-push-extend character output)
                          (setf escaped-p nil))
                         ((eql character escape-character)
                          (vector-push-extend backslash output)
                          (setf escaped-p t))
                         (t
                          (when (eql character backslash)
                            (vector-push-extend backslash output))
                          (vector-push-extend character output))))
          output))))

(defun sql-like-match-p (value pattern)
  "Match LIKE wildcards by character for text and by byte for bytea."
  (let* ((text-p (stringp value))
         (many (if text-p #\% 37))
         (one (if text-p #\_ 95))
         (escape (if text-p #\\ 92))
         (input 0)
         (token 0)
         (retry-input nil)
         (retry-token nil))
    (loop while (< input (length value))
          for item = (when (< token (length pattern)) (elt pattern token))
          do (cond
               ((eql item many)
                ;; A percent and adjacent underscores can match a single run.
                ;; Check its trailing escape even if the underscores use all input.
                (loop while (< token (length pattern))
                      for wildcard = (elt pattern token)
                      do (cond ((eql wildcard many) (incf token))
                               ((eql wildcard one)
                                (when (= input (length value))
                                  (return-from sql-like-match-p nil))
                                (incf input)
                                (incf token))
                               (t (return))))
                (when (= token (length pattern))
                  (return-from sql-like-match-p t))
                (when (and (= (1+ token) (length pattern))
                           (eql (elt pattern token) escape))
                  (ereport "22025" "LIKE pattern must not end with escape character"))
                (setf retry-input input retry-token token))
               (t
                (let ((escaped-p (eql item escape)))
                  (when escaped-p
                    (when (= (1+ token) (length pattern))
                      (ereport "22025" "LIKE pattern must not end with escape character"))
                    (setf item (elt pattern (1+ token))))
                  (cond ((or (eql item (elt value input)) (and (not escaped-p) (eql item one)))
                         (incf input)
                         (incf token (if escaped-p 2 1)))
                        (retry-token
                         (setf input (incf retry-input) token retry-token))
                        (t (return-from sql-like-match-p nil)))))))
    (loop while (and (< token (length pattern)) (eql (elt pattern token) many))
          do (incf token))
    (= token (length pattern))))

(defun like-infix-literal (pattern fold-p)
  "Prepare a text search key only for %literal%. The scalar matcher
retains patterns with more wildcards, escape handling or errors."
  (let ((end (1- (length pattern))))
    (when (and (plusp end) (char= (char pattern 0) #\%) (char= (char pattern end) #\%)
               (loop for i from 1 below end never (member (char pattern i) '(#\_ #\\ #\%))))
      (let ((literal (subseq pattern 1 end)))
        (if fold-p (sql-lower-c literal) literal)))))

(defun sql-like-operator (operator value pattern &optional literal)
  "LITERAL is a pre-folded key from LIKE-INFIX-LITERAL for a bound scan.
ILIKE under C can test that key without allocating a lowercased row."
  (let* ((fold-p (find #\* operator))
         (matches
           (cond (literal
                  (not (null (if fold-p
                                 (search literal value
                                         :test (lambda (a b) (= (char-code a) (ascii-lower-code (char-code b)))))
                                 (search literal value :test #'char=)))))
                 (fold-p (sql-like-match-p (sql-lower-c value) (sql-lower-c pattern)))
                 (t (sql-like-match-p value pattern)))))
    (if (char= (char operator 0) #\!) (not matches) matches)))

(defun eval-typed-sql-comparison (operator left right left-expression right-expression)
  "Use operand types when runtime representations are shared between SQL types."
  (let ((left-type (expr-type left-expression))
        (right-type (expr-type right-expression)))
    (cond
      ((and (eq left-type :aclitem) (eq right-type :aclitem))
       (sql-strict-let ((a left) (b right))
         (sql-aclitem-equal-p a b)))
      ((mixed-datetime-comparison-p left-type right-type)
       (sql-strict-let ((a left) (b right))
         (sql-compare operator (sql-mixed-datetime-compare a b left-type right-type) 0)))
      (t (sql-compare operator left right)))))

(declaim (inline scalar-arithmetic-type))

(defun scalar-arithmetic-type (expr)
  "Identify the integer, decimal or IEEE operation shared by both evaluators.
The result type alone cannot distinguish subtraction of two pg_lsn values
from decimal subtraction, or dates from integers."
  (let ((op (second expr)))
    (when (and (= (length op) 1) (find (char op 0) "+-*/%"))
      (let ((type (expr-type expr))
            (left (expr-type (third expr)))
            (right (expr-type (fourth expr))))
        (when (case type
                ((:int2 :int4 :int8)
                 (and (member left '(:int2 :int4 :int8)) (member right '(:int2 :int4 :int8))))
                (:numeric
                 (and (member left '(:int2 :int4 :int8 :numeric)) (member right '(:int2 :int4 :int8 :numeric))))
                ((:float4 :float8) (and (eq left type) (eq right type))))
          type)))))

(defun eval-binop-expression (expr env)
  (let ((op (second expr))
        (l (eval-expr (third expr) env))
        (r (eval-expr (fourth expr) env)))
    (when (and (eq (first expr) :indeterminate-comparison)
               (not (or (eq l +null+) (eq r +null+))))
      (cond ((and (sql-array-p l) (sql-array-p r))
             (cond ((member op '("=" "<>") :test #'string=)
                    (return-from eval-binop-expression (sql-array-equality l r op t)))
                   ((distinctness-operator-p op)
                    (let ((same (sql-array-equality l r "=" t)))
                      (return-from eval-binop-expression
                        (if (string= op "IS DISTINCT FROM") (not same) same))))
                   (t (check-indeterminate-array-ordering l r op))))
            (t (report-indeterminate-comparison-collation op))))
    (let ((type (scalar-arithmetic-type expr)))
      (case type
        ((:int2 :int4 :int8)
         (return-from eval-binop-expression
           (sql-cast-value (sql-arith op l r) type type -1)))
        (:numeric
         (return-from eval-binop-expression
           (sql-strict-let ((a l) (b r)) (sql-numeric-arithmetic op a b))))
        ((:float4 :float8)
         (return-from eval-binop-expression
           (sql-strict-let ((a l) (b r)) (sql-float-arithmetic op a b))))))
    (when (distinctness-operator-p op)
      (let ((same (if (or (eq l +null+) (eq r +null+))
                      (eq l r)
                      (eval-typed-sql-comparison "=" l r (third expr) (fourth expr)))))
        (return-from eval-binop-expression
          (if (string= op "IS DISTINCT FROM") (not same) same))))
    (if (or (pattern-comparison-operator-p op) (member op '("=" "<>" "<" "<=" ">" ">=") :test #'string=))
        (eval-typed-sql-comparison op l r (third expr) (fourth expr))
        (let ((value (cond ((or (eq l +null+) (eq r +null+)) +null+)
                           ((and (eq (expr-type (third expr)) :inet)
                                 (member op '("<<" "<<=" ">>" ">>=" "&&") :test #'string=))
                            (sql-inet-predicate op l r))
                           ((and (eq (expr-type (third expr)) :pg-lsn)
                                 (eq (expr-type (fourth expr)) :pg-lsn))
                            (sql-wal-lsn-diff l r))
                           ((eq (expr-type expr) :pg-lsn)
                            (if (eq (expr-type (third expr)) :pg-lsn)
                                (sql-pg-lsn-offset op l r)
                                (sql-pg-lsn-offset op r l)))
                           ((and (string= op "-") (eq (expr-type (third expr)) :inet))
                            (if (eq (expr-type expr) :inet)
                                (sql-inet-subtract-offset l r)
                                (sql-inet-distance l r)))
                           ((and (string= op "+") (eq (expr-type expr) :inet))
                            (if (eq (expr-type (third expr)) :inet)
                                (sql-inet-offset l r)
                                (sql-inet-offset r l)))
                           ((and (eq (expr-type expr) :inet) (member op '("&" "|") :test #'string=))
                            (sql-inet-bitwise op l r))
                           ((and (eq (expr-type (third expr)) :aclitem-array)
                                 (eq (expr-type (fourth expr)) :aclitem)
                                 (member op '("+" "-" "@>") :test #'string=))
                            (cond ((string= op "+") (sql-acl-insert l r))
                                  ((string= op "-") (sql-acl-remove l r))
                                  (t (sql-acl-contains-p l r))))
                           ((and (sql-array-p l) (member op '("@>" "<@" "&&") :test #'string=))
                            (sql-array-predicate op l r
                                                 (getf (cddddr expr) :indeterminate-collation-p)))
                           ((member op '("@>" "<@" "?" "?|" "?&") :test #'string=)
                            (sql-jsonb-predicate op l r))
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
                           ((or (member (expr-type (third expr)) '(:time :timetz :timestamp :timestamptz :interval))
                                (member (expr-type (fourth expr)) '(:time :timetz :timestamp :timestamptz :interval)))
                            (sql-temporal-arithmetic op l r (expr-type (third expr)) (expr-type (fourth expr))
                                                     #'sql-session-timezone))
                           ((or (eq (expr-type (third expr)) :date) (eq (expr-type (fourth expr)) :date))
                            (sql-date-arithmetic op l r (expr-type (third expr)) (expr-type (fourth expr))))
                           ((member op '("&" "|" "#" "<<" ">>") :test #'string=)
                            (if (eq (expr-type expr) :bit)
                                (if (member op '("<<" ">>") :test #'string=)
                                    (sql-bit-shift l r (string= op "<<"))
                                    (sql-bitwise-logical op l r))
                                (sql-integer-bitwise op l r (expr-type expr))))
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

(defun sql-concatenate-arrays (left right)
  "Join arrays along the outer dimension, retaining its lower bound."
  (cond ((eq left +null+) right)
        ((eq right +null+) left)
        ((zerop (length (sql-array-elements right))) left)
        ((zerop (length (sql-array-elements left))) right)
        (t
         (let* ((left-dims (sql-array-dimensions left))
                (right-dims (sql-array-dimensions right))
                (left-bounds (sql-array-lower-bounds left))
                (right-bounds (sql-array-lower-bounds right))
                (difference (- (length left-dims) (length right-dims)))
                (outer (if (minusp difference) right left))
                (outer-dims (sql-array-dimensions outer)))
           (unless (and (<= -1 difference 1)
                        (equal (if (minusp difference) left-dims (rest left-dims))
                               (if (plusp difference) right-dims (rest right-dims)))
                        (equal (if (minusp difference) left-bounds (rest left-bounds))
                               (if (plusp difference) right-bounds (rest right-bounds))))
             (ereport "2202E" "cannot concatenate incompatible arrays"))
           (make-sql-array
            :element-type-id (sql-array-element-type-id outer)
            :elements (concatenate 'vector (sql-array-elements left) (sql-array-elements right))
            :dimensions (cons (+ (first outer-dims)
                                 (if (zerop difference) (first right-dims) 1))
                              (rest outer-dims))
            :lower-bounds (sql-array-lower-bounds outer))))))

(defun eval-row-order (expression environment)
  "Stop at the first unequal or NULL pair, evaluating each reached operand once."
  (let ((operator (second expression)))
    (loop for left in (third expression) for right in (fourth expression)
          for flags = (getf (cddddr expression) :indeterminate-fields) then (cdr flags)
          for a = (eval-expr left environment)
          for b = (eval-expr right environment)
          do (when (or (eq a +null+) (eq b +null+))
               (return-from eval-row-order +null+))
             (when (car flags)
               (if (and (sql-array-p a) (sql-array-p b))
                   (check-indeterminate-array-ordering a b operator)
                   (report-indeterminate-comparison-collation operator)))
             (check-sql-array-ordering a b)
             (let* ((left-type (expr-type left))
                    (right-type (expr-type right))
                    (comparison (if (mixed-datetime-comparison-p left-type right-type)
                                    (sql-mixed-datetime-compare a b left-type right-type)
                                    (compare-3way a b))))
               (unless (zerop comparison)
                 (return-from eval-row-order (sql-compare operator comparison 0)))))
    (sql-compare operator 0 0)))

(defun sql-negate-value (type value)
  "Negate a non-NULL operand with the overflow rules of its SQL type."
  (case type
    (:interval (sql-interval-add (make-sql-interval 0 0 0) value t))
    (:numeric (sql-numeric-negate value))
    ((:int2 :int4 :int8) (sql-cast-value (- value) type type -1))
    (otherwise (- value))))

(declaim (inline eval-function-expression))
(defun native-integer-evaluator (call)
  "Resolve exact unary and binary integer bindings with no routine context."
  (when (and (eq (first call) :func) (member (expr-type call) '(:int2 :int4 :int8)))
    (let* ((arguments (third call))
           (options (cdddr call))
           (signature (getf options :builtin-argument-types)))
      (when (and (not (getf options :routine-signature))
                 (consp signature) (member (length signature) '(1 2))
                 (= (length signature) (length arguments))
                 (every (lambda (type argument)
                          (and (member type '(:int2 :int4 :int8)) (eq type (expr-type argument))))
                        signature arguments))
        (let* ((builtin (find-scalar-builtin-signature (second call) signature))
               (evaluate (and builtin (scalar-builtin-evaluator builtin))))
          (when (and evaluate (not (consp evaluate))
                     (scalar-builtin-strict-p builtin)
                     (eq (scalar-builtin-volatility builtin) :immutable)
                     (eq (scalar-builtin-result-type builtin) (expr-type call)))
            evaluate))))))
(defun native-unary-integer-column (call)
  "Return the strict immutable evaluator and zero-based input slot."
  (when (and (eq (first call) :func) (null (rest (third call)))
             (eq (first (first (third call))) :col))
    (let ((evaluate (native-integer-evaluator call)))
      (when evaluate (values evaluate (1- (second (first (third call)))))))))
(defun native-length-input (expression)
  "Return the inline length mode and operand of an exact native binding."
  (let* ((name (second expression))
         (octets-p (string= name "octet_length"))
         (length-p (string= name "length")))
    (when (or octets-p length-p (string= name "char_length") (string= name "character_length"))
      (let ((signature (getf (cdddr expression) :builtin-argument-types))
            (input (first (third expression))))
        (when (and (consp signature) (null (rest signature)))
          (case (first signature)
            (:bytea (when (or octets-p length-p) (values :octets input)))
            (:text (values (if octets-p :octets :characters)
                           (varchar-text-column-argument input signature)))))))))

(defun native-length-inline-value (value mode)
  (cond ((eq value +null+) +null+)
        ((eq mode :octets) (sql-varlena-octet-length value))
        ((heap-inline-character-count-p value) (heap-inline-character-count-size value))
        (t (length value))))
(defun native-concat-length (left right mode type)
  "Measure two non-NULL concatenation operands using the native result limits."
  (ecase type
    (:bytea
     (if (and (typep left '(vector (unsigned-byte 8)))
              (typep right '(vector (unsigned-byte 8))))
         (sql-bytea-concat-size (length left) (length right))
         (native-length-inline-value (sql-bytea-concat left right) mode)))
    (:text
     (let ((characters (and (stringp left) (stringp right)
                            (+ (length left) (length right)))))
       ;; Allow four UTF-8 bytes per character plus the varlena header.
       (if (and characters
                (<= characters (min (floor (- #x3fffffff 4) 4)
                                    (1- array-dimension-limit)
                                    (1- array-total-size-limit))))
           (ecase mode
             (:characters characters)
             (:octets (+ (sql-text-octet-length left) (sql-text-octet-length right))))
           (native-length-inline-value (sql-text-concat left right) mode))))))
(defun eval-native-concat-length (argument env mode type)
  "Count native text or bytea concatenation without materializing the result when possible."
  (sql-strict-let ((left (eval-expr (second argument) env))
                   (right (eval-expr (third argument) env)))
    (native-concat-length left right mode type)))
(defun eval-function-expression (expr env)
  "Evaluate a bound scalar call, including scan-private TOAST operands."
  (let ((binding (getf (cdddr expr) :index-inline-omitted)))
    (when binding
      (return-from eval-function-expression (eval-index-inline-routine expr env binding))))
  (when (getf (cdddr expr) :deferred-routine-defaults)
    (return-from eval-function-expression (eval-deferred-routine-defaults expr env)))
  (let ((slice (assoc expr *toast-slice-current* :test #'eq)))
    (when (and slice (eq env (fourth (cdr slice))))
      (let ((mode (toast-length-mode expr)))
        (return-from eval-function-expression
          (if mode
              (eval-toast-length mode (cdr slice))
              (eval-toast-substring (third expr) (cdr slice) (expr-type expr)))))))
  (unless *statement-statistics-store*
    (let ((evaluate (getf (cdddr expr) :portal-unary-routine-evaluator)))
      (when evaluate
        (return-from eval-function-expression (funcall evaluate (eval-expr (first (third expr)) env))))))
  ;; Exact native length bindings need neither an argument list nor a
  ;; catalog lookup. Keep external TOAST slices on the path above.
  (multiple-value-bind (mode argument) (native-length-input expr)
    (when mode
      (return-from eval-function-expression
        (let ((concat-type (when (eq (first argument) :concat) (expr-type argument)))
              (measure (when (and (eq (first argument) :func) (not *statement-statistics-store*))
                         (let ((options (cdddr argument)))
                           (unless (or (getf options :index-inline-omitted)
                                       (getf options :deferred-routine-defaults))
                             (getf options :portal-unary-routine-length-evaluator))))))
          (cond (measure (funcall measure (eval-expr (first (third argument)) env) mode))
                ((member concat-type '(:text :bytea))
                 (eval-native-concat-length argument env mode concat-type))
                (t (native-length-inline-value (eval-expr argument env) mode)))))))
  (let* ((unused (getf (cdddr expr) :portal-inline-unused-arguments))
         (arguments
           (if unused
               (loop for argument in (third expr) for index from 0
                     collect (if (logbitp index unused) +null+ (eval-expr argument env)))
               (mapcar (lambda (argument) (eval-expr argument env)) (third expr)))))
    (eval-func (second expr) arguments (first (third expr)) expr)))

(defun json-predicate-text-kind (text)
  (let ((start (position-if-not (lambda (c) (find c '(#\Space #\Tab #\Newline #\Return)))
                                text)))
    (when start
      (case (char text start)
        (#\{ :object)
        (#\[ :array)
        (otherwise :scalar)))))

(defun json-predicate-bytea-text (bytes)
  (when (find 0 bytes)
    (ereport "22021" "invalid byte sequence for encoding UTF8"))
  (handler-case (bytes->string bytes)
    (sb-int:character-decoding-error ()
      (ereport "22021" "invalid byte sequence for encoding UTF8"))))

(defun eval-json-predicate (expression environment)
  (let* ((input (second expression))
         (value (eval-expr input environment))
         (kind (third expression))
         (unique-keys-p (fourth expression))
         (type (expr-type input)))
    (cond
      ((eq value +null+) +null+)
      ((eq type :jsonb)
       (let ((root (sql-jsonb-value value)))
         (or (eq kind :any)
             (eq kind (cond ((jsonb-object-value-p root) :object)
                            ((and (vectorp root) (not (stringp root))) :array)
                            (t :scalar))))))
      (t
       (let ((text (if (eq type :bytea) (json-predicate-bytea-text value) value)))
         (and (or (eq kind :any) (eq kind (json-predicate-text-kind text)))
              (or (and (eq type :json) (not unique-keys-p))
                  (handler-case (progn (sql-json-input text :unique-keys-p unique-keys-p) t)
                    (pg-error (condition)
                      (unless (member (pg-error-sqlstate condition) '("22P02" "22P05")
                                      :test #'string=)
                        (error condition))
                      nil)))))))))

(defun eval-tableoid (expr)
  "An absent source is a null-extended row. A negative OID immediately
after the positive source ID records the leaf that produced a parent row."
  (let ((presence *query-row-presence*))
    (unless (simple-vector-p presence)
      (ereport "XX000" "tableoid evaluation requires source presence metadata"))
    (let ((slot (position (second expr) presence)))
      (cond ((null slot) +null+)
            ((and (< (1+ slot) (length presence)) (minusp (svref presence (1+ slot))))
             (- (svref presence (1+ slot))))
            (t (getf (cddr expr) :table-oid))))))

(defun eval-expr (expr env)
  (case (first expr)
    (:parameter (query-parameter-slot (second expr) *query-parameter-values*))
    (:subplan (eval-sublink-result expr env))
    (:assignment (eval-subquery-assignment expr env))
    (:subquery-output *subquery-output-value*)
    (:outer-ref (eval-outer-reference expr))
    ((:const :scalar-array-const) (second expr))
    (:coalesce (eval-coalesce-expression expr env))
    (:nullif (eval-nullif-expression expr env))
    (:case (eval-case-expression expr env))
    (:simple-case
     (let ((*simple-case-value* (eval-expr (second expr) env)))
       (eval-case-expression (third expr) env)))
    (:case-test *simple-case-value*)
    ((:any :all) (eval-any-expression expr env))
    (:array-length (eval-array-length expr env))
    (:cast (sql-cast-value (eval-expr (second expr) env)
                           (expr-type (second expr)) (expr-type expr) (expr-typmod expr)))
    (:bool (second expr))
    (:row-order (eval-row-order expr env))
    (:row-constructor
     (make-sql-record
      :fields (getf (cddr expr) :fields)
      :values (map 'vector (lambda (field) (eval-expr field env)) (second expr))))
    (:whole-row (eval-whole-row-expression expr env))
    (:tableoid (eval-tableoid expr))
    (:array (eval-array-constructor expr env))
    (:array-subscript (eval-array-subscript expr env))
    (:array-slice (eval-array-slice expr env))
    (:array-assign
     (if (eq (expr-type expr) :jsonb)
         (eval-jsonb-subscript-assignment expr env)
         (eval-array-assignment expr env)))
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
     (let ((type (expr-type expr)))
       (if (sql-array-element-type type)
           (sql-concatenate-arrays (eval-expr (second expr) env) (eval-expr (third expr) env))
           (sql-strict-let ((left (eval-expr (second expr) env))
                            (right (eval-expr (third expr) env)))
             (case type
               (:bytea (sql-bytea-concat left right))
               (:varbit (sql-bit-concat left right))
               (:jsonb (sql-jsonb-concat left right))
               (otherwise (sql-text-concat left right)))))))
    ((:binop :indeterminate-comparison) (eval-binop-expression expr env))
    (:unary
     (sql-strict-let ((value (eval-expr (third expr) env)))
       (cond
         ((string= (second expr) "+") value)
         ((string= (second expr) "~")
          (case (expr-type expr)
            (:bit (sql-bit-complement value))
            (:inet (sql-inet-complement value))
            (otherwise (lognot value))))
         ((member (second expr) '("@" "|/" "||/") :test #'string=)
          (eval-func (cond ((string= (second expr) "@") "abs")
                           ((string= (second expr) "|/") "sqrt")
                           (t "cbrt"))
                     (list value) (third expr)))
         ((string= (second expr) "-")
          (sql-negate-value (expr-type expr) value))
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
    (:is-json (eval-json-predicate expr env))
    (:is-bool
     (let ((v (eval-expr (second expr) env))
           (want (fourth expr))
           (neg (third expr)))
       (let ((result (cond ((eq want :unknown) (eq v +null+))
                           ((eq v +null+) nil)
                           ((eq v t) (eq want t))
                           (t (eq want nil)))))
         (if neg (not result) result))))
    (:func (eval-function-expression expr env))
    (t
     (ereport "XX000" "cannot evaluate expression ~a" expr))))
