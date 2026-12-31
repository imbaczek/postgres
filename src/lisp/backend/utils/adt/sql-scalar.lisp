;;;; Strict and three-valued operations on scalar SQL values and arrays.

(in-package #:pg)

(defmacro sql-strict-let (bindings &body body)
  "Evaluate all BINDINGS once, returning SQL NULL if any value is NULL."
  `(let* ,bindings
     (if (or ,@(mapcar (lambda (binding)
                         `(eq ,(first binding) +null+))
                       bindings))
         +null+
         (progn ,@body))))

(defun true-p (v)
  (and v (not (eq v +null+))))

(defun sql-inet-predicate (operator left right)
  "Apply the family and prefix tests used by PostgreSQL's network operators."
  (multiple-value-bind (left-address left-prefix) (sql-inet-parts left)
    (multiple-value-bind (right-address right-prefix) (sql-inet-parts right)
      (and (= (length left-address) (length right-address))
           (cond ((string= operator "<<") (> left-prefix right-prefix))
                 ((string= operator "<<=") (>= left-prefix right-prefix))
                 ((string= operator ">>") (< left-prefix right-prefix))
                 ((string= operator ">>=") (<= left-prefix right-prefix))
                 (t t))
           (zerop (compare-inet-prefix left-address right-address
                                       (min left-prefix right-prefix)))))))

(defun sql-inet-complement (value)
  "Invert every address bit and preserve the original prefix."
  (multiple-value-bind (address prefix) (sql-inet-parts value)
    (make-sql-inet :address (map '(vector (unsigned-byte 8)) (lambda (octet) (logxor octet #xff)) address)
                   :prefix prefix)))

(defun sql-inet-bitwise (operator left right)
  "Combine all address bits, keeping the longer of the input prefixes."
  (multiple-value-bind (left-address left-prefix) (sql-inet-parts left)
    (multiple-value-bind (right-address right-prefix) (sql-inet-parts right)
      (let ((and-p (string= operator "&")))
        (unless (= (length left-address) (length right-address))
          (ereport "22023" "cannot ~a inet values of different sizes" (if and-p "AND" "OR")))
        (make-sql-inet :address (map '(vector (unsigned-byte 8))
                                     (if and-p #'logand #'logior) left-address right-address)
                       :prefix (max left-prefix right-prefix))))))

(defun sql-inet-offset (value offset)
  "Add a signed byte carry across the address while preserving the prefix."
  (multiple-value-bind (address prefix) (sql-inet-parts value)
    (let ((result (make-array (length address) :element-type '(unsigned-byte 8))))
      (loop for index downfrom (1- (length address)) to 0
            for total = (+ (aref address index) offset)
            do (setf (aref result index) (ldb (byte 8 0) total)
                     offset (ash total -8)))
      (unless (zerop offset)
        (ereport "22003" "result is out of range"))
      (make-sql-inet :address result :prefix prefix))))

(defun sql-inet-subtract-offset (value offset)
  "Match inetmi_int8's negation in the signed 64-bit input width."
  (sql-inet-offset value (if (= offset (- (ash 1 63))) offset (- offset))))

(defun sql-inet-distance (left right)
  "Subtract address bits as inetmi does, ignoring both prefix lengths."
  (let ((left-address (sql-inet-parts left))
        (right-address (sql-inet-parts right)))
    (unless (= (length left-address) (length right-address))
      (ereport "22023" "cannot subtract inet values of different sizes"))
    (let ((difference 0))
      (map nil (lambda (a b) (setf difference (+ (ash difference 8) (- a b))))
           left-address right-address)
      ;; C checks int64 sign extension after subtracting in the IPv6 width.
      (when (= (length left-address) 16)
        (let ((bits (ldb (byte 128 0) difference)))
          (setf difference (if (logbitp 127 bits) (- bits (ash 1 128)) bits))))
      (unless (typep difference '(signed-byte 64))
        (ereport "22003" "result is out of range"))
      difference)))

(defun sql-text-concat (left right)
  "Keep compact operands compact while preserving wide Unicode text."
  (if (and (typep left 'base-string) (typep right 'base-string))
      (let* ((left-length (length left))
             (result (make-string (+ left-length (length right)) :element-type 'base-char)))
        (replace result left)
        (replace result right :start1 left-length)
        result)
      (concatenate 'string left right)))

(defun sql-local-datetime-bound (local local-type zoned-p)
  "Return the timestamp bound and the direction of any finite overflow."
  (when (eq local-type :date)
    (cond ((= local #x7fffffff) (return-from sql-local-datetime-bound +int8-max+))
          ((= local (- #x80000000)) (return-from sql-local-datetime-bound +int8-min+))
          (t (setf local (* local +sql-microseconds-per-day+))
             (when (> local 9223371331199999999)
               (return-from sql-local-datetime-bound (values +int8-max+ 1))))))
  (when (and zoned-p (/= local +int8-min+) (/= local +int8-max+))
    (setf local (sql-timezone-local-to-instant (sql-session-timezone) local))
    (cond ((< local -211813488000000000)
           (return-from sql-local-datetime-bound (values +int8-min+ -1)))
          ((> local 9223371331199999999)
           (return-from sql-local-datetime-bound (values +int8-max+ 1)))))
  local)

(defun sql-local-datetime-compare (local local-type instant zoned-p)
  "Compare a date or wall timestamp to a timestamp, preserving finite overflow order."
  (multiple-value-bind (bound overflow)
      (sql-local-datetime-bound local local-type zoned-p)
    (if overflow
        (if (= instant bound) (- overflow) overflow)
        (compare-3way bound instant))))

(defun sql-mixed-datetime-compare (left right left-type right-type)
  "Compare unlike types in the datetime family, interpreting wall time in the session zone."
  (let ((zoned-p (or (eq left-type :timestamptz) (eq right-type :timestamptz))))
    (if (or (eq left-type :date) (eq right-type :timestamptz))
        (sql-local-datetime-compare left left-type right zoned-p)
        (- (sql-local-datetime-compare right right-type left zoned-p)))))

(defun array-search-element-match-p (call needle item)
  (if (or (eq needle +null+) (eq item +null+))
      (eq needle item)
      (progn
        (when (getf (cdddr call) :indeterminate-collation-p)
          (report-indeterminate-comparison-collation "="))
        (sql-compare "=" needle item))))

(defun eval-sql-array-edit (call arguments)
  "Replace matching elements, or remove them from a one-dimensional array."
  (destructuring-bind (array needle &optional (replacement nil replace-p)) arguments
    (when (eq array +null+) (return-from eval-sql-array-edit +null+))
    (let ((elements (sql-array-elements array))
          (dimensions (sql-array-dimensions array))
          (type (sql-array-element-type-id array)))
      (when (zerop (length elements)) (return-from eval-sql-array-edit array))
      (when (and (not replace-p) (rest dimensions))
        (ereport "0A000" "removing elements from multidimensional arrays is not supported"))
      (require-sql-equality-operator type)
      (flet ((match-p (item) (array-search-element-match-p call needle item)))
        (declare (dynamic-extent #'match-p))
        (let* ((result (if replace-p
                           (substitute-if replacement #'match-p elements)
                           (remove-if #'match-p elements)))
               (count (length result)))
          (make-sql-array :element-type-id type :elements result
                          :dimensions (when (plusp count) (if replace-p dimensions (list count)))
                          :lower-bounds (when (plusp count) (sql-array-lower-bounds array))))))))

(defun eval-sql-array-search (call arguments)
  "Search a one-dimensional array using SQL equality and its stored lower bound."
  (destructuring-bind (array needle &optional (start nil start-p)) arguments
    (when (eq array +null+) (return-from eval-sql-array-search +null+))
    (destructuring-bind (&optional lower &rest more) (sql-array-lower-bounds array)
      (when more
        (ereport "0A000" "searching for elements in multidimensional arrays is not supported"))
      (let* ((all-p (string= (second call) "array_positions"))
             (elements (sql-array-elements array))
             (matches nil))
        (unless (or (null lower)
                    (and (eq needle +null+) (not (find +null+ elements))))
          (when (and start-p (eq start +null+))
            (ereport "22004" "initial position must not be null"))
          (require-sql-equality-operator (sql-array-element-type-id array))
          (loop for index from (if start-p (max 0 (- start lower)) 0) below (length elements)
                for item = (aref elements index)
                when (array-search-element-match-p call needle item)
                  do (let ((position (+ lower index)))
                       (unless all-p (return-from eval-sql-array-search position))
                       (push position matches))))
        (if all-p
            (let ((count (length matches)))
              (make-sql-array :element-type-id :int4
                              :elements (coerce (nreverse matches) 'vector)
                              :dimensions (when (plusp count) (list count))
                              :lower-bounds (when (plusp count) '(1))))
            +null+)))))

(defun sql-compare (op a b)
  (declare (inline compare-nonnull-sql-datums))
  (sql-strict-let ((left a) (right b))
    (cond ((like-operator-p op) (sql-like-operator op left right))
          ((string= op "^@") (sql-text-starts-with left right))
          ((regex-operator-p op) (sql-regex-operator op left right))
          (t (compare-nonnull-sql-datums op left right)))))

(defun sql-array-predicate (operator left right &optional indeterminate-collation-p)
  "Match array_contain_compare: NULL elements never match, and dimensions are ignored."
  (check-sql-array-element-comparison left right nil)
  (let* ((subset (if (string= operator "@>") right left))
         (superset (if (string= operator "@>") left right))
         (candidates (sql-array-elements superset))
         (acl-p (eq (sql-array-element-type-id subset) :aclitem)))
    (let ((elements (sql-array-elements subset))
          (overlap-p (string= operator "&&")))
      (flet ((matches-p (item)
               (and (not (eq item +null+))
                    (loop for candidate across candidates for index from 1
                          when (zerop (logand index 4095)) do (check-for-interrupts)
                            thereis (and (not (eq candidate +null+))
                                         (progn
                                           (when indeterminate-collation-p
                                             (report-indeterminate-comparison-collation operator))
                                           (or (eql item candidate)
                                               (if acl-p (sql-aclitem-equal-p item candidate)
                                                   (sql-compare "=" item candidate)))))))))
        (loop for item across elements for index from 1
              when (zerop (logand index 4095)) do (check-for-interrupts)
                when (eq (matches-p item) overlap-p) do (return overlap-p)
                  finally (return (not overlap-p)))))))

(defun sql-integer-arithmetic-operator (operator)
  "Resolve an integer operator independently of its operands."
  (when (= (length operator) 1)
    (case (char operator 0)
      (#\+ #'+)
      (#\- #'-)
      (#\* #'*)
      (#\/ (lambda (left right)
             (when (zerop right) (ereport "22012" "division by zero"))
             (truncate left right)))
      (#\% (lambda (left right)
             (when (zerop right) (ereport "22012" "division by zero"))
             (rem left right))))))

(defun sql-numeric-to-pg-lsn (value)
  "Round a numeric to an unsigned 64-bit LSN using PostgreSQL's conversion rules."
  (when (sql-numeric-special-p value)
    (ereport "0A000" "cannot convert ~a to pg_lsn"
             (if (eq value :numeric-nan) "NaN" "infinity")))
  (let ((result (sql-numeric-rounded-coefficient value 0)))
    (unless (typep result '(unsigned-byte 64))
      (ereport "22023" "pg_lsn out of range"))
    result))

(defun sql-pg-lsn-offset (operator lsn amount)
  "Apply a numeric byte offset and round the combined result to a valid LSN."
  (when (eq amount :numeric-nan)
    (ereport "0A000" "~a" (if (string= operator "+") "cannot add NaN to pg_lsn"
                              "cannot subtract NaN from pg_lsn")))
  (sql-numeric-to-pg-lsn (sql-numeric-arithmetic operator (sql-numeric-result lsn 0) amount)))

(declaim (sb-ext:maybe-inline sql-arith))

(defun sql-arith (op a b &optional arithmetic)
  "Apply SQL integer arithmetic with common operand checks.
Compiled expressions can provide the resolved operator to skip string dispatch."
  (sql-strict-let ((left a) (right b))
    (unless (and (integerp left) (integerp right))
      (ereport "42883" "operator does not exist: ~a ~a ~a"
               (type-of left) op (type-of right)))
    (funcall (or arithmetic (sql-integer-arithmetic-operator op)
                 (ereport "XX000" "bad arithmetic operator ~a" op))
             left right)))

(defun sql-3val-and (a b)
  (cond ((or (eq a nil) (eq b nil)) nil)
        ((and (eq a t) (eq b t)) t)
        (t +null+)))

(defun sql-3val-or (a b)
  (cond ((or (eq a t) (eq b t)) t)
        ((and (eq a nil) (eq b nil)) nil)
        (t +null+)))

(defun sql-3val-not (a)
  (cond ((eq a +null+) +null+)
        (a nil)
        (t t)))

(defun sql-in-value (value candidates negated-p &optional projection)
  "Evaluate membership with SQL NULL semantics and a single left-hand value."
  (let ((result
          (loop with null-seen-p = nil
                for candidate in candidates
                for match = (sql-compare "=" value (if projection (funcall projection candidate) candidate))
                when (eq match t) return t
                  when (eq match +null+) do (setf null-seen-p t)
                    finally (return (if null-seen-p +null+ nil)))))
    (if negated-p (sql-3val-not result) result)))

(defun sql-integer-gcd-lcm (left right type lcm-p)
  "Compute integer GCD or LCM, checking the result against TYPE's range."
  (let* ((divisor (gcd left right))
         (result (if lcm-p
                     (if (zerop divisor) 0 (abs (* (truncate left divisor) right)))
                     divisor))
         (maximum (if (eq type :int4) +int4-max+ +int8-max+)))
    (when (> result maximum)
      (ereport "22003" "~a out of range" (if (eq type :int4) "integer" "bigint")))
    result))

(defun sql-factorial (number)
  "Compute PostgreSQL's numeric factorial, checking for interrupts."
  (when (minusp number) (ereport "22003" "factorial of a negative number is undefined"))
  (when (> number 32177) (ereport "22003" "value overflows numeric format"))
  (let ((result (if (zerop number) 1 number)))
    ;; Like numeric_fac, check before each multiplication; 0, 1 and 2
    ;; have no loop iterations and therefore no loop interrupt check.
    (loop for factor downfrom (1- number) above 1
          do (check-for-interrupts)
             (setf result (* result factor)))
    (sql-numeric-result result 0)))

(defun sql-integer-mod (left right)
  (sql-arith "%" left right))

(defun sql-inet-hash-bytes (value)
  "Encode family, prefix and address, the payload hashed by C's hashinet."
  (multiple-value-bind (address prefix) (sql-inet-parts value)
    (let* ((size (length address))
           (bytes (make-array (+ 2 size) :element-type '(unsigned-byte 8))))
      (setf (aref bytes 0) (ecase size (4 2) (16 3))
            (aref bytes 1) prefix)
      (replace bytes address :start1 2))))

(defun sql-inet-set-masklen (value prefix)
  "Replace the network prefix without changing the address bits."
  (let* ((address (sql-inet-parts value))
         (width (* 8 (length address)))
         (bits (if (= prefix -1) width prefix)))
    (unless (<= 0 bits width)
      (ereport "22023" "invalid mask length: ~d" bits))
    (make-sql-inet :address (copy-seq address) :prefix bits)))

(defun sql-inet-mask (value operation)
  "Apply a network or host mask, preserving the original prefix for broadcast."
  (multiple-value-bind (address prefix) (sql-inet-parts value)
    (let ((result (make-array (length address) :element-type '(unsigned-byte 8))))
      (dotimes (index (length address))
        (let* ((bits (min 8 (max 0 (- prefix (* index 8)))))
               (host-mask (1- (ash 1 (- 8 bits)))))
          (setf (aref result index)
                (ecase operation
                  (:netmask (logxor #xff host-mask))
                  (:hostmask host-mask)
                  (:broadcast (logior (aref address index) host-mask))))))
      (make-sql-inet :address result
                     :prefix (if (eq operation :broadcast) prefix (* 8 (length address)))))))

(defun sql-minmax (better-p arguments)
  "Select an extremum, ignoring NULL unless every input is NULL."
  (let ((result +null+))
    (dolist (value arguments result)
      (unless (eq value +null+)
        (when (or (eq result +null+) (funcall better-p (compare-3way value result)))
          (setf result value))))))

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
                                 (sql-timetz-compare-wrapping value (sql-width-bucket-timetz-at bytes mid))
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
