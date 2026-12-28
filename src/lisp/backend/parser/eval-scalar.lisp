;;;; eval-scalar.lisp -- Scalar comparison, arithmetic, and SQL builtin implementations.

(in-package #:pg)

(defun true-p (v)
  (and v (not (eq v +null+))))

(defun compare-integer-vectors (left right &optional difference-p)
  "Compare integer elements lexically, returning the first difference when requested."
  (loop for a across left
        for b across right
        unless (= a b)
          do (return-from compare-integer-vectors
               (if difference-p (- a b) (if (< a b) -1 1))))
  (cond ((< (length left) (length right)) -1)
        ((> (length left) (length right)) 1)
        (t 0)))

(defun compare-sql-array-values (left right)
  (loop for a across left for b across right
        for comparison = (cond ((and (eq a +null+) (eq b +null+)) 0)
                               ((eq a +null+) 1) ((eq b +null+) -1)
                               (t (compare-3way a b)))
        unless (zerop comparison) do (return-from compare-sql-array-values comparison))
  (cond ((< (length left) (length right)) -1)
        ((> (length left) (length right)) 1) (t 0)))

(defun sql-hash-only-type-p (type)
  "Recognize equality types that lack a default ordering operator."
  (member (or (sql-array-element-type type) type) '(:xid :aclitem)))

(defun check-record-field-comparison (type ordering-p)
  "Check the reached field's support before handling NULL values.
Equality and ordering require separate support. As in typcache, array support
depends on its element type. Nested record fields are checked only when their
non-NULL record value is reached."
  (when (eq type :unknown)
    (ereport "42883" "could not identify ~a for type unknown"
             (if ordering-p "a comparison function" "an equality operator")))
  (when (and ordering-p (sql-hash-only-type-p type))
    (ereport "42883" "could not identify a comparison function for type ~a"
             (sql-type-display-name type)))
  (when (member type '(:cstring :cstring-array))
    (ereport "42883" "could not identify ~a for type ~a"
             (if ordering-p "a comparison function" "an equality operator")
             (if (eq type :cstring-array) "cstring[]" "cstring")))
  (when (member type '(:json :json-array))
    (if ordering-p
        (ereport "42883" "could not identify a comparison function for type ~a"
                 (if (eq type :json-array) "json[]" "json"))
        (json-equality-or-order-error type nil))))

(defun compare-sql-records (left right ordering-p)
  "Compare record fields in order, with NULL equal to NULL and greater than non-NULL.
Check each reached pair's declared types and support before inspecting its values.
Equality uses field equality operators, since equality need not imply ordering.
Stop at the first difference, leaving later field types and counts unchecked."
  (loop for left-field in (sql-record-fields left)
        for right-field in (sql-record-fields right)
        for a across (sql-record-values left)
        for b across (sql-record-values right)
        for comparison =
                       (progn
                         (unless (eq (second left-field) (second right-field))
                           (ereport "42804" "cannot compare dissimilar record types"))
                         (check-record-field-comparison (second left-field) ordering-p)
                         (cond ((and (eq a +null+) (eq b +null+)) 0)
                               ((eq a +null+) 1)
                               ((eq b +null+) -1)
                               (ordering-p (compare-3way a b))
                               ((sql-compare "=" a b) 0)
                               (t 1)))
        unless (zerop comparison) do (return-from compare-sql-records comparison))
  (unless (= (length (sql-record-fields left)) (length (sql-record-fields right)))
    (ereport "42804" "cannot compare record types with different numbers of columns"))
  0)

(declaim (inline sql-string-compare))

#+(and sbcl 64-bit)
(defun compare-simple-base-strings (left right)
  "Compare compact strings in character order. Skip equal complete words
without pinning. EQUAL-PACKED-WORD-PREFIX also accepts unaligned byte spans
and pins both buffers, which costs more for frequent short comparisons."
  (declare (type simple-base-string left right)
           (optimize (speed 3) (safety 1)))
  (let* ((common (min (length left) (length right)))
         (words (ash common -3))
         (start (loop for i fixnum below words
                      while (= (sb-kernel:%vector-raw-bits left i)
                               (sb-kernel:%vector-raw-bits right i))
                      finally (return (* 8 i)))))
    (loop for i fixnum from start below common
          for a = (schar left i) for b = (schar right i)
          do (cond ((char< a b) (return -1))
                   ((char> a b) (return 1)))
          finally (return (signum (- (length left) (length right)))))))

(defun sql-string-compare (left right)
  "Return a three-way result using the first differing character or length.
Use a direct word comparison for compact strings and skip shared prefixes
before STRING/= on long character strings."
  #+(and sbcl 64-bit)
  (when (and (typep left 'simple-base-string) (typep right 'simple-base-string))
    (return-from sql-string-compare (compare-simple-base-strings left right)))
  (let* ((start
           #+(or x86-64 arm64)
           (let ((common (min (length left) (length right))))
             (if (and (>= common 32)
                      (typep left '(simple-array character (*)))
                      (typep right '(simple-array character (*))))
                 (ash (equal-packed-word-prefix left right 0 (ash common 2)) -2)
                 0))
           #-(or x86-64 arm64) 0)
         (difference (if (zerop start) (string/= left right)
                         (string/= left right :start1 start :start2 start))))
    (cond ((null difference) 0)
          ((= difference (length left)) -1)
          ((= difference (length right)) 1)
          ((char< (char left difference) (char right difference)) -1)
          (t 1))))

(defun sql-btree-equal-image-p (type-oid)
  "Return true for classes that opt into the B-tree equal-image support function."
  (declare (ignore type-oid))
  t)

(defun compare-inet-prefix (left right prefix)
  "Compare leading network bits with PostgreSQL's bitncmp return convention."
  (multiple-value-bind (octets bits) (floor prefix 8)
    (dotimes (index octets)
      (let ((order (- (aref left index) (aref right index))))
        (unless (zerop order) (return-from compare-inet-prefix order))))
    (if (zerop bits)
        0
        (let ((mask (byte bits (- 8 bits))))
          (signum (- (ldb mask (aref left octets))
                     (ldb mask (aref right octets))))))))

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

(defun compare-sql-inet (left right)
  "Order inet values by family, common prefix bits, prefix length, then host bits."
  (multiple-value-bind (left-address left-prefix) (sql-inet-parts left)
    (multiple-value-bind (right-address right-prefix) (sql-inet-parts right)
      (let ((family-order (- (length left-address) (length right-address))))
        (cond ((not (zerop family-order)) (signum family-order))
              ((= left-prefix right-prefix)
               (compare-integer-vectors left-address right-address t))
              (t
               (let ((order (compare-inet-prefix left-address right-address
                                                 (min left-prefix right-prefix))))
                 (if (zerop order) (- left-prefix right-prefix) order))))))))

(defun compare-3way (a b)
  (cond
    ;; Integer datums already have a total order. Mixed numeric pairs
    ;; still need decimal scaling and the SQL ordering of special values.
    ((and (integerp a) (integerp b))
     (cond ((< a b) -1) ((> a b) 1) (t 0)))
    ((and (sql-jsonb-p a) (sql-jsonb-p b)) (sql-jsonb-compare a b))
    ((and (member a '(t nil)) (member b '(t nil)))
     (cond ((eq a b) 0) (a 1) (t -1)))
    ((and (sql-numeric-p a) (sql-numeric-p b))
     (sql-numeric-compare a b))
    ((and (sql-timetz-p a) (sql-timetz-p b)) (sql-timetz-compare a b))
    ((and (sql-uuid-p a) (sql-uuid-p b)) (sql-uuid-compare a b))
    ((and (typep a 'sql-inet) (typep b 'sql-inet)) (compare-sql-inet a b))
    ((and (sql-interval-p a) (sql-interval-p b))
     (let ((left (sql-interval-comparison-value a)) (right (sql-interval-comparison-value b)))
       (cond ((< left right) -1) ((> left right) 1) (t 0))))
    ((and (floatp a) (floatp b)) (sql-float-compare a b))
    ((and (numberp a) (numberp b))
     (cond ((< a b) -1) ((> a b) 1) (t 0)))
    ((and (stringp a) (stringp b))
     (sql-string-compare a b))
    ((and (typep a '(simple-array (unsigned-byte 8) (*)))
          (typep b '(simple-array (unsigned-byte 8) (*))))
     (compare-octet-vector-to-span a b 0 (length b)))
    ((and (vectorp a) (vectorp b)
          (every #'integerp a) (every #'integerp b))
     (compare-integer-vectors a b))
    ((and (sql-record-p a) (sql-record-p b))
     (compare-sql-records a b t))
    ((and (sql-array-p a) (vectorp b) (not (stringp b)))
     (compare-3way a (make-sql-array :element-type-id :int2 :elements b
                                     :dimensions (list (length b)) :lower-bounds '(0))))
    ((and (vectorp a) (not (stringp a)) (sql-array-p b))
     (compare-3way (make-sql-array :element-type-id :int2 :elements a
                                   :dimensions (list (length a)) :lower-bounds '(0)) b))
    ((and (sql-array-p a) (sql-array-p b))
     (when (and (sql-oidvector-p a) (sql-oidvector-p b))
       (let* ((left (sql-array-elements a))
              (right (sql-array-elements b))
              (length-difference (- (length left) (length right))))
         (return-from compare-3way
           (if (zerop length-difference)
               (compare-integer-vectors left right)
               length-difference))))
     (when (or (eq (sql-array-element-type-id a) :json) (eq (sql-array-element-type-id b) :json))
       (ereport "42883" "could not identify a comparison function for type json"))
     (let ((comparison (compare-sql-array-values (sql-array-elements a) (sql-array-elements b))))
       (if (zerop comparison)
           (let ((rank-comparison (- (length (sql-array-dimensions a)) (length (sql-array-dimensions b)))))
             (if (zerop rank-comparison)
                 (let ((dimensions (compare-integer-vectors (coerce (sql-array-dimensions a) 'vector)
                                                            (coerce (sql-array-dimensions b) 'vector))))
                   (if (zerop dimensions)
                       (compare-integer-vectors (coerce (sql-array-lower-bounds a) 'vector)
                                                (coerce (sql-array-lower-bounds b) 'vector))
                       dimensions))
                 rank-comparison))
           comparison)))
    ((and (vectorp a) (vectorp b)) (compare-sql-array-values a b))
    (t
     (ereport "42883" "operator does not exist: ~a and ~a"
              (type-of a) (type-of b)))))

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

(defun check-sql-array-element-comparison (left right ordering-p)
  "Check declared element support before comparing values with shared storage types."
  (let* ((left-type (sql-array-element-type-id left))
         (right-type (sql-array-element-type-id right))
         (unsupported (if ordering-p '(:json :cstring :xid :aclitem) '(:json :cstring)))
         (missing (cond ((member left-type unsupported) left-type)
                        ((member right-type unsupported) right-type))))
    (when missing
      (ereport "42883" "could not identify ~a for type ~a"
               (if ordering-p "a comparison function" "an equality operator")
               (string-downcase (symbol-name missing))))))

(defun check-sql-array-ordering (left right)
  (when (and (sql-array-p left) (sql-array-p right))
    (check-sql-array-element-comparison left right t)))

(defun check-indeterminate-array-ordering (left right operator)
  "Report an unresolved collation only when ordering reaches non-NULL elements."
  (loop for a across (sql-array-elements left)
        for b across (sql-array-elements right)
        do (cond ((and (eq a +null+) (eq b +null+)))
                 ((or (eq a +null+) (eq b +null+)) (return))
                 (t (report-indeterminate-comparison-collation operator)))))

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

(defun sql-array-equality (left right operator &optional indeterminate-collation-p)
  "Check array shape before applying element equality, which does not require ordering."
  (let ((equal-p
          (when (and (equal (sql-array-dimensions left) (sql-array-dimensions right))
                     (equal (sql-array-lower-bounds left) (sql-array-lower-bounds right)))
            (check-sql-array-element-comparison left right nil)
            (loop for a across (sql-array-elements left)
                  for b across (sql-array-elements right)
                  always (cond ((or (eq a +null+) (eq b +null+)) (eq a b))
                               (t
                                (when indeterminate-collation-p
                                  (report-indeterminate-comparison-collation operator))
                                (if (eq (sql-array-element-type-id left) :aclitem)
                                    (sql-aclitem-equal-p a b)
                                    (sql-compare "=" a b))))))))
    (if (string= operator "=") equal-p (not equal-p))))

(defun sql-compare (op a b)
  (sql-strict-let ((left a) (right b))
    (when (like-operator-p op)
      (return-from sql-compare (sql-like-operator op left right)))
    (when (string= op "^@")
      (return-from sql-compare (sql-text-starts-with left right)))
    (when (regex-operator-p op)
      (return-from sql-compare (sql-regex-operator op left right)))
    (when (and (sql-array-p left) (sql-array-p right))
      (when (member op '("=" "<>") :test #'string=)
        (return-from sql-compare
          (sql-array-equality left right op)))
      (check-sql-array-ordering left right))
    (when (and (string= op "=") (or (sql-aclitem-p left) (sql-aclitem-p right)))
      (return-from sql-compare (sql-aclitem-equal-p left right)))
    (let ((c (if (and (sql-record-p left) (sql-record-p right)
                      (member op '("=" "<>") :test #'string=))
                 (compare-sql-records left right nil)
                 (compare-3way left right))))
      (cond
        ((string= op "=") (zerop c))
        ((string= op "<>") (not (zerop c)))
        ((string= op "<") (minusp c))
        ((string= op "<=") (not (plusp c)))
        ((string= op ">") (plusp c))
        ((string= op ">=") (not (minusp c)))
        (t (ereport "XX000" "bad comparison operator ~a" op))))))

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

;;; Backend signaling takes an integer PID and a bigint timeout.
;;; The strict builtin evaluator handles NULL before coercion.

(defun admin-pid-arg (value)
  (let ((n (cond
             ((integerp value) value)
             ((stringp value)
              (handler-case-nonfatal
               (parse-integer value :junk-allowed nil)
               (e
                (ereport "22P02"
                         "invalid input syntax for type integer: \"~a\""
                         value))))
             (t (ereport "22P02"
                         "invalid input syntax for type integer: \"~a\""
                         value)))))
    (unless (<= +int4-min+ n +int4-max+)
      (ereport "22003" "integer out of range"))
    n))

(defun sql-cancel-backend (pid)
  (admin-cancel-backend (admin-pid-arg pid)))

(defun admin-timeout-arg (value)
  (let ((n (cond
             ((integerp value) value)
             ((stringp value)
              (handler-case-nonfatal
               (parse-integer value :junk-allowed nil)
               (e
                (ereport "22P02"
                         "invalid input syntax for type bigint: \"~a\""
                         value))))
             (t (ereport "22P02"
                         "invalid input syntax for type bigint: \"~a\""
                         value)))))
    (unless (<= +int8-min+ n +int8-max+)
      (ereport "22003" "bigint out of range"))
    n))

(defun sql-last-wal-receive-lsn ()
  (or (getf *physical-recovery-state* :receive-lsn) +null+))

(defun sql-last-wal-replay-lsn ()
  (or *last-replay-lsn* +null+))

(defun check-sql-current-wal-position ()
  "Reject the current WAL position functions on a server in recovery."
  (when (recovery-in-progress-p)
    (ereport "55000" "recovery is in progress"
             :hint "WAL control functions cannot be executed during recovery.")))

(defun sql-create-restore-point (name)
  "Only a superuser may create a durable restore point on the primary."
  (sql-strict-let ((name name))
    (unless (nth-value 1 (sql-current-role-identity))
      (ereport "42501" "permission denied for function pg_create_restore_point"))
    (check-sql-current-wal-position)
    (when (eq *wal-level* :minimal)
      (ereport "55000" "WAL level not sufficient for creating a restore point"))
    (unless (and (<= 1 (length (string->bytes name)) 63) (not (find (code-char 0) name)))
      (ereport "22023" "restore point name must contain 1 to 63 non-NUL bytes"))
    (wal-create-restore-point name)))

(defun sql-current-wal-lsn ()
  (check-sql-current-wal-position)
  (sb-thread:with-mutex (*wal-lock*)
    (wal-current-written-lsn-under-lock)))

(defun sql-current-wal-insert-lsn ()
  "Return the end of the last inserted WAL record on the primary."
  (check-sql-current-wal-position)
  *wal-end-lsn*)

(defun sql-current-wal-flush-lsn ()
  (check-sql-current-wal-position)
  *wal-durable-lsn*)

(defun sql-last-xact-replay-timestamp ()
  (let ((timestamp (or *last-replay-xact-timestamp* 0)))
    (if (zerop timestamp) +null+ timestamp)))

(defun sql-logical-replica-identity-columns (table-name)
  (with-write-lock
    (let ((table (and (stringp table-name) (lookup-table table-name))))
      (unless table
        (ereport "42P01" "relation \"~a\" does not exist" table-name))
      (format nil "~{~d~^,~}"
              (sort (copy-list (logical-project-identity
                                (logical-live-column-slots table)
                                (logical-table-replica-identity table)))
                    #'<)))))

(defun sql-logical-publication-definition (name)
  (with-write-lock
    (let ((publication (lookup-publication name))
          (db (current-database)))
      (unless publication
        (ereport "42704" "publication \"~a\" does not exist" name))
      (catalog-readable-data-string (publication-definition-data publication db)))))

(defun sql-logical-table-definition (name)
  (with-write-lock
    (let ((table (lookup-table name)))
      (unless table
        (ereport "42P01" "table \"~a\" does not exist" name))
      (when (pg-class-view-definition table)
        (ereport "42809" "relation \"~a\" is a view" name))
      (require-ordinary-table table "logical table export")
      (catalog-table-definition-sql table))))

(defun sql-logical-sequence-state (name)
  (with-write-lock
    (let ((sequence (lookup-sequence name)))
      (unless sequence
        (ereport "42P01" "sequence \"~a\" does not exist" name))
      (catalog-readable-data-string
       (list :name (pg-sequence-name sequence)
             :oid (pg-sequence-oid sequence)
             :start (pg-sequence-start-value sequence)
             :increment (pg-sequence-increment sequence)
             :min (pg-sequence-min-value sequence)
             :max (pg-sequence-max-value sequence)
             :last (pg-sequence-last-value sequence)
             :called (pg-sequence-called-p sequence))))))

(defun sql-logical-replication-bootstrap ()
  (with-write-lock
    (catalog-readable-data-string
     (catalog-replication-bootstrap-data (current-database) *current-snapshot* t))))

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

(defun sql-backend-pid ()
  (if *backend* (backend-pid *backend*) 0))

(defun sql-current-xact-id ()
  "Assign and return the current top-level transaction ID."
  (prevent-recovery-primary-operation "pg_current_xact_id()")
  (get-current-top-xid))

(defun sql-current-xact-id-if-assigned ()
  "Read the current top-level transaction ID without assigning it."
  (or (backend-xid *backend*) +null+))

(defun sql-txid-current ()
  "Return the backend's top-level transaction ID, assigning it at execution.
Reject recovery before assignment. The deprecated SQL int8 result interprets
the full 64-bit ID as a signed value."
  (let ((xid (sql-current-xact-id)))
    (if (logbitp 63 xid) (- xid (ash 1 64)) xid)))

(defun sql-version ()
  (format nil "PostgreSQL ~a (pg-lisp 0.1)" *server-version*))

(defun sql-lisp-runtime ()
  (format nil "~a ~a" (lisp-implementation-type) (lisp-implementation-version)))

(defun sql-cluster-identity ()
  (catalog-cluster-identity *catalog*))

(defun sql-logical-transactional-ddl-supported ()
  "Reject a publisher hierarchy before subscriber setup can alter either endpoint."
  (with-write-lock-if-needed
    (require-unpartitioned-session "logical subscription publisher"))
  (wal-native-slot-plugin-p "pg_lisp_transactional"))

(defun sql-current-database ()
  (backend-database *backend*))

(defun sql-system-user ()
  "Return the connection's authenticated identity, or SQL NULL for trust."
  (or (and *backend* (backend-authenticated-system-user *backend*)) +null+))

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

(defun sql-terminate-backend (pid &optional (timeout 0))
  (admin-terminate-backend (admin-pid-arg pid) (admin-timeout-arg timeout)))

(defun sql-nextval (name &optional expected-oid)
  (unless (stringp name) (ereport "42883" "nextval expects one sequence name string"))
  (if expected-oid
      (sequence-nextval name expected-oid)
      (sequence-nextval (check-sequence-function-relation name t))))

(defun sql-currval (name &optional expected-oid)
  (unless (stringp name) (ereport "42883" "currval expects one sequence name string"))
  (if expected-oid
      (with-write-lock-if-needed
        (sequence-currval name expected-oid))
      (sequence-currval (check-sequence-function-relation name t))))

(defun sql-setval (name value &optional (is-called t) expected-oid)
  (unless (and (stringp name) (integerp value) (member is-called '(t nil)))
    (ereport "42883" "setval expects a sequence name, int8 value, and optional boolean"))
  (if expected-oid
      (sequence-setval name value is-called expected-oid)
      (sequence-setval (check-sequence-function-relation name t) value is-called)))

(defun view-call-sequence-oid (call)
  (let ((name (first (third call))))
    (when (eq (first name) :const)
      (when (getf (cddr name) :view-missing-regclass-oid)
        (ereport "XX000" "could not open relation with OID ~d"
                 (getf (cddr name) :view-missing-regclass-oid)))
      (when (getf (cddr name) :view-nonsequence-oid)
        (ereport "42809" "\"~a\" is not a sequence" (second name)))
      (getf (cddr name) :view-sequence-oid))))

(defun sequence-call-target (call argument)
  "Return the name and admitted OID used by the sequence primitives."
  (unless (integerp argument)
    (return-from sequence-call-target (values argument (view-call-sequence-oid call))))
  (with-write-lock-if-needed
    (let* ((system (sql-system-relation-definition argument))
           (name (or (and system (sql-system-relation-descriptor-name system))
                     (sql-public-relation-name-by-oid argument (current-database))))
           (sequence (and name (not system) (lookup-sequence name))))
      (unless name
        (ereport "XX000" "could not open relation with OID ~d" argument))
      (unless (and sequence (= (pg-sequence-oid sequence) argument))
        (ereport "42809" "\"~a\" is not a sequence" name))
      (values name argument))))

(defun eval-sql-nextval (call arguments)
  (multiple-value-bind (name oid) (sequence-call-target call (first arguments))
    (sql-nextval name oid)))

(defun eval-sql-currval (call arguments)
  (multiple-value-bind (name oid) (sequence-call-target call (first arguments))
    (sql-currval name oid)))

(defun eval-sql-setval (call arguments)
  (destructuring-bind (name value &optional (is-called t)) arguments
    (multiple-value-bind (target oid) (sequence-call-target call name)
      (sql-setval target value is-called oid))))

(defun scalar-builtin-for-call (name arguments first-argument)
  (let ((candidates (gethash name *scalar-builtin-descriptors*)))
    (if (rest candidates)
        (scalar-builtin-for-evaluation candidates (length arguments) first-argument)
        (first candidates))))

(declaim (ftype function evaluate-stored-scalar-routine))

(defstruct select-stored-routine-cache
  catalog backend database map call signature routine others)

(defvar *select-stored-routine-cache* nil
  "Committed routine lookup cache for one SELECT execution slice.")

(defvar *bound-call-operand-p* nil
  "Report a missing admitted function by OID while evaluating a bound CALL operand.")

(defun require-admitted-stored-routine (call routine &optional snapshot)
  "Keep the bound OID when its stored signature has moved to a new name."
  (let ((oid (getf (cdddr call) :routine-oid)))
    (unless (and routine (= oid (pg-routine-oid routine)))
      (setf routine
            (typecase snapshot
              (catalog-transaction (catalog-transaction-find-by-oid snapshot :routine oid t))
              (hash-table
               (loop for candidate being the hash-values of snapshot
                     when (= oid (pg-routine-oid candidate)) return candidate))
              (t (sql-stored-routine-by-oid oid))))
      (unless routine
        (if (or *use-portal-routine-catalog* *bound-call-operand-p*)
            (ereport "XX000" "cache lookup failed for function ~d" oid)
            (ereport "42883" "function ~a no longer exists with the admitted signature" (second call)))))
    routine))

(defun fill-select-stored-routine-cache (cache call signature)
  "Fill the cache under the writer lock from one immutable published routine map."
  (flet ((resolve ()
           (let* ((database (current-database))
                  (map (or (and *use-portal-routine-catalog* (backend-portal-routine-catalog *backend*))
                           (database-routines database)))
                  (routine (require-admitted-stored-routine call (gethash signature map) map))
                  (same-map-p (and (eq map (select-stored-routine-cache-map cache))
                                   (eq *backend* (select-stored-routine-cache-backend cache))
                                   (eq *catalog* (select-stored-routine-cache-catalog cache)))))
             (unless same-map-p
               (setf (select-stored-routine-cache-others cache) nil))
             (let ((previous (select-stored-routine-cache-call cache)))
               (when (and same-map-p previous (not (eq previous call)))
                 (let ((others (or (select-stored-routine-cache-others cache)
                                   (setf (select-stored-routine-cache-others cache)
                                         (make-hash-table :test #'eq)))))
                   ;; Nested SQL evaluation can analyze a fresh call per input row.
                   (when (>= (hash-table-count others) 8)
                     (clrhash others))
                   (setf (gethash previous others)
                         (cons (select-stored-routine-cache-signature cache)
                               (select-stored-routine-cache-routine cache))))))
             (setf (select-stored-routine-cache-catalog cache) *catalog*
                   (select-stored-routine-cache-backend cache) *backend*
                   (select-stored-routine-cache-database cache) database
                   (select-stored-routine-cache-map cache) map
                   (select-stored-routine-cache-call cache) call
                   (select-stored-routine-cache-signature cache) signature
                   (select-stored-routine-cache-routine cache) routine)
             routine)))
    (with-write-lock-if-needed
      (resolve))))

(defun lookup-stored-routine-for-call (call &optional (signature (getf (cdddr call) :routine-signature)))
  "Resolve the admitted signature without accepting a drop/recreate under the same name."
  (let ((inlined (getf (cdddr call) :portal-inline-routine)))
    (when inlined (return-from lookup-stored-routine-for-call inlined)))
  (when (and *use-portal-routine-catalog*
             (backend-portal-routine-accept-pending-p *backend*))
    (accept-relation-catalog-changes))
  (let ((oid (getf (cdddr call) :bootstrap-routine-oid)))
    (when oid
      (return-from lookup-stored-routine-for-call
        (require-admitted-stored-routine call (sql-stored-routine-by-oid oid)))))
  (let* ((cache *select-stored-routine-cache*)
         (transaction (backend-catalog-transaction *backend*))
         (private-entry (when (and *use-portal-routine-catalog* transaction)
                          (gethash (cons :routine signature)
                                   (catalog-transaction-names transaction)))))
    (cond
      (private-entry
       (require-admitted-stored-routine call (catalog-transaction-entry-object private-entry) transaction))
      ((or (null cache) (and transaction (not *use-portal-routine-catalog*)))
       (require-admitted-stored-routine call (visible-stored-routine signature)))
      (t
       (when (eq cache :empty)
         (setf cache (make-select-stored-routine-cache) *select-stored-routine-cache* cache))
       (when (and (eq *backend* (select-stored-routine-cache-backend cache))
                  (eq *catalog* (select-stored-routine-cache-catalog cache))
                  (eq (select-stored-routine-cache-map cache)
                      (or (and *use-portal-routine-catalog* (backend-portal-routine-catalog *backend*))
                          (database-routines (select-stored-routine-cache-database cache)))))
         (when (and (eq call (select-stored-routine-cache-call cache))
                    (eq signature (select-stored-routine-cache-signature cache)))
           (return-from lookup-stored-routine-for-call (select-stored-routine-cache-routine cache)))
         (let* ((others (select-stored-routine-cache-others cache))
                (entry (and others (gethash call others))))
           (when (and entry (eq signature (car entry)))
             (return-from lookup-stored-routine-for-call (cdr entry)))))
       (fill-select-stored-routine-cache cache call signature)))))

(defvar *routine-default-expansion-depth* 0)

(defun eval-deferred-routine-defaults (call environment)
  "Evaluate omitted operands using the current descriptor of the bound callee."
  (when (>= *routine-default-expansion-depth* 64)
    (ereport "54001" "SQL routine default expansion depth limit exceeded"))
  (let* ((*routine-default-expansion-depth* (1+ *routine-default-expansion-depth*))
         (routine (lookup-stored-routine-for-call call))
         (arguments
           (loop for argument in (third call)
                 for type in (pg-routine-argument-types routine)
                 for default in (pg-routine-argument-defaults routine)
                 collect (eval-expr
                          (or argument
                              (when default
                                (coerce-common-expression
                                 (analyze-routine-argument-default default) type))
                              (ereport "42883" "function ~a no longer has the admitted default"
                                       (pg-routine-name routine)))
                          environment))))
    (evaluate-stored-scalar-routine routine arguments
                                    (getf (cdddr call) :routine-input-collation))))

(defun executable-native-builtin (name arguments first-argument call)
  "Use the analyzed signature. Unary operators and syntax such as GREATEST
can reach the evaluator without a catalog signature and need input lookup."
  (let ((signature (getf (cdddr call) :builtin-argument-types :unbound)))
    (if (eq signature :unbound)
        (scalar-builtin-for-call name arguments first-argument)
        (find-scalar-builtin-signature name signature))))

(defun current-index-inline-mask (routine call binding)
  "Keep omitted arguments unevaluated after a routine catalog change."
  (when routine
    (let ((original-mask (cdr binding)))
      (if (= (car binding) (pg-routine-generation routine))
          original-mask
          (multiple-value-bind (admitted-p mask)
              (portal-inline-sql-routine-p routine (third call))
            (when (and admitted-p (= (logand mask original-mask) original-mask))
              mask))))))

(defun eval-index-inline-routine (call environment binding)
  "Skip unused index arguments while retaining the exact runtime routine identity."
  (let* ((routine (lookup-stored-routine-for-call call))
         (omitted (or (current-index-inline-mask routine call binding)
                      (ereport "42P17" "function ~s no longer supports its index expression"
                               (pg-routine-name routine))))
         (arguments (loop for expression in (third call) for slot from 0
                          collect (if (logbitp slot omitted) +null+
                                      (eval-expr expression environment)))))
    (evaluate-stored-scalar-routine routine arguments (getf (cdddr call) :routine-input-collation) t)))

(defun eval-func (name args &optional first-argument call)
  (let ((signature (and call (getf (cdddr call) :routine-signature))))
    (when signature
      (let ((evaluate (getf (cdddr call) :bootstrap-inline-evaluator)))
        (when evaluate (return-from eval-func (funcall evaluate args))))
      (when (and (getf (cdddr call) :bootstrap-fixed-p)
                 (not (getf (cdddr call) :portal-inline-routine)))
        (return-from eval-func
          (eval-scalar-builtin (sql-native-procedure-by-oid (getf (cdddr call) :bootstrap-routine-oid))
                               args first-argument call)))
      (return-from eval-func
        (evaluate-stored-scalar-routine (lookup-stored-routine-for-call call signature) args
                                        (getf (cdddr call) :routine-input-collation)
                                        (getf (cdddr call) :portal-inline-routine)
                                        (routine-call-record-fields (cdddr call))))))
  (let ((builtin (executable-native-builtin name args first-argument call)))
    (if builtin
        (eval-scalar-builtin builtin args first-argument call)
        (ereport "42883" "function ~a(...) does not exist" name))))
