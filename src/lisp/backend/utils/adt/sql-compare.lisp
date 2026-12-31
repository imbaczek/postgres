;;;; Datum ordering, equality and canonical grouping keys.

(in-package #:pg)

(defun json-equality-or-order-error (type ordering-p)
  (ereport "42883" "could not identify an ~a operator for type ~a"
           (if ordering-p "ordering" "equality")
           (if (eq type :json-array) "json[]" "json")))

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

(defun require-sql-equality-operator (type)
  "Check whether a grouping or duplicate-elimination key supports equality."
  (case type
    ((:json :json-array) (json-equality-or-order-error type nil))
    ((:cstring :cstring-array)
     (ereport "42883" "could not identify an equality operator for type ~a"
              (if (eq type :cstring-array) "cstring[]" "cstring")))))

(defun require-sql-ordering-operator (type)
  "Reject sort keys without a default ordering operator during analysis."
  (cond ((member type '(:json :json-array))
         (json-equality-or-order-error type t))
        ((or (member type '(:cstring :cstring-array))
             (sql-hash-only-type-p type))
         (ereport "42883" "could not identify an ordering operator for type ~a"
                  (sql-type-display-name type)))))

(defun report-indeterminate-comparison-collation (operator)
  (ereport "42P22" "could not determine which collation to use for ~a"
           (cond ((member operator '("~~" "!~~") :test #'string=) "LIKE")
                 ((member operator '("~~*" "!~~*") :test #'string=) "ILIKE")
                 ((member operator '("~" "!~" "~*" "!~*") :test #'string=) "regular expression")
                 (t "string comparison"))
           :hint "Use the COLLATE clause to set the collation explicitly."))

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
                               ((compare-nonnull-sql-datums "=" a b) 0)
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
                                    (compare-nonnull-sql-datums "=" a b))))))))
    (if (string= operator "=") equal-p (not equal-p))))

(declaim (sb-ext:maybe-inline compare-nonnull-sql-datums))

(defun compare-nonnull-sql-datums (op left right)
  "Apply a relational operator to two non-NULL datums. Record and array
equality recurse here after handling NULL fields and validating type support."
  (when (and (sql-array-p left) (sql-array-p right))
    (when (member op '("=" "<>") :test #'string=)
      (return-from compare-nonnull-sql-datums
        (sql-array-equality left right op)))
    (check-sql-array-ordering left right))
  (when (and (string= op "=") (or (sql-aclitem-p left) (sql-aclitem-p right)))
    (return-from compare-nonnull-sql-datums (sql-aclitem-equal-p left right)))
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
      (t (ereport "XX000" "bad comparison operator ~a" op)))))

(defun sql-group-value-payload (value)
  ;; Equal values must have equal grouping keys, including values nested in
  ;; records or arrays. In particular, numeric display scale is not significant.
  ;; Check record field support before building the key, even for NULL fields.
  (cond
    ((sql-jsonb-p value) (list :jsonb (sql-jsonb-equality-key value)))
    ((sql-decimal-p value) (sql-numeric-rational value))
    ((floatp value) (sql-float-group-key value))
    ((sql-uuid-p value) (list :uuid (coerce (sql-uuid-bytes value) 'list)))
    ((typep value 'sql-inet)
     (multiple-value-bind (address prefix) (sql-inet-parts value)
       (list :inet prefix (coerce address 'list))))
    ((sql-aclitem-p value)
     (list :aclitem (sql-aclitem-grantee value) (sql-aclitem-grantor value)
           (sql-aclitem-privileges value) (sql-aclitem-grant-options value)))
    ((sql-interval-p value) (sql-interval-comparison-value value))
    ((sql-timetz-p value) (multiple-value-list (sql-timetz-comparison-values value)))
    ((sql-array-p value)
     (list :array (sql-array-element-type-id value)
           (sql-array-dimensions value) (sql-array-lower-bounds value)
           (map 'list #'sql-group-value-payload (sql-array-elements value))))
    ((sql-record-p value)
     (list :record (mapcar #'second (sql-record-fields value))
           (loop for field in (sql-record-fields value)
                 for datum across (sql-record-values value)
                 do (check-record-field-comparison (second field) nil)
                 collect (sql-group-value-payload datum))))
    ((consp value) (cons (sql-group-value-payload (car value))
                         (sql-group-value-payload (cdr value))))
    ((and (vectorp value) (not (stringp value)))
     (map 'list #'sql-group-value-payload value))
    (t value)))

(defun sql-group-value-key (value type)
  "Build a SQL-value key; SQL NULLs compare equal for grouping."
  (if (eq value +null+)
      (list :null type)
      (list :value type
            (sql-group-value-payload value))))
