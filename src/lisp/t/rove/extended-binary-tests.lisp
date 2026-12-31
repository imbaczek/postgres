;;;; Unit tests for extended query protocol binary input/output codecs.
(in-package #:pg)

;;;; Unit tests for extended query protocol binary input codecs and numeric output.

(defun extbin-bytes (&rest parts)
  (let* ((vecs (mapcar (lambda (p)
                         (cond ((stringp p) (string->bytes p))
                               ((vectorp p) p)
                               ((integerp p) (make-array 1 :element-type '(unsigned-byte 8)
                                                           :initial-element p))
                               (t (error "unexpected part ~s" p))))
                       parts))
         (total (reduce #'+ vecs :key #'length))
         (out (make-array total :element-type '(unsigned-byte 8)))
         (pos 0))
    (dolist (v vecs out)
      (replace out v :start1 pos)
      (incf pos (length v)))))

(defun extbin-i32 (n)
  (u32-to-bytes (logand n #xffffffff)))

(defun extbin-i64 (n)
  (sql-integer-to-bytea n :int8))

(cl-spec:defproperty integer-field-network-order
    ((high (range integer 0 #xffffffff)) (low (range integer 0 #xffffffff)))
  (:about extended-binary-input sql-integer-to-bytea sql-bytea-to-integer)
  (:trials (:normal 128))
  (loop with value = (+ (* high #x100000000) low)
        for type in '(:int2 :int4 :int8)
        for size in '(2 4 8)
        for modulus = (expt 256 size)
        for unsigned = (mod value modulus)
        for signed = (if (< unsigned (/ modulus 2)) unsigned (- unsigned modulus))
        for expected = (loop for i downfrom (1- size) to 0
                             collect (mod (floor value (expt 256 i)) 256))
        for out = (make-array (+ size 2) :element-type '(unsigned-byte 8) :initial-element 67)
        for bytes = (sql-integer-to-bytea signed type)
        always
        (and (equalp (sql-integer-to-bytea unsigned type out 1)
                     (concatenate 'vector '(67) expected '(67)))
             (equalp bytes (coerce expected 'vector))
             (= signed (extended-binary-input bytes type 1)
                (sql-bytea-to-integer bytes type))
             (loop for i from 1 to size
                   always (= (mod unsigned (expt 256 (- size i)))
                             (sql-bytea-to-integer (subseq bytes i) type))))))

(rove:deftest binary-integers-and-bytea-casts
    (unit-check-property 'integer-field-network-order
                         :seed 33821 :profile :normal :expected-trials 128)
  (loop for type in '(:int2 :int4 :int8)
        for size in '(2 4 8)
        for short = (make-array (1- size) :element-type '(unsigned-byte 8) :initial-element 255)
        for long = (make-array (1+ size) :element-type '(unsigned-byte 8) :initial-element 0)
        do (rove:ok (= (1- (expt 256 (1- size))) (sql-bytea-to-integer short type)))
           (rove:ok (signals-sqlstate-p "08P01" (extended-binary-input short type 1)))
           (rove:ok (signals-sqlstate-p "22P03" (extended-binary-input long type 1)))
           (rove:ok (signals-sqlstate-p "22003" (sql-bytea-to-integer long type))))
  (let* ((backing (make-array 10 :element-type '(unsigned-byte 8)
                                 :initial-contents '(11 128 0 0 0 0 0 0 0 33)))
         (displaced (make-array 9 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 8
                                  :displaced-to backing :displaced-index-offset 1)))
    (dolist (bytes (list displaced #(128 0 0 0 0 0 0 0)))
      (rove:ok (= +int8-min+ (extended-binary-input bytes :int8 1)))
      (rove:ok (= (ash 1 63) (bytes-to-u64 bytes 0))))
    (rove:ok (= +int8-min+ (read-wire-integer backing 1 :int8))))
  (let ((bits (make-array 8 :element-type '(unsigned-byte 8) :initial-element 255)))
    (rove:ok (= -1 (extended-binary-input bits :int8 1)))
    (dolist (type '(:pg-lsn :oid8 :xid8))
      (rove:ok (= #xffffffffffffffff (extended-binary-input bits type 1))))))

(rove:deftest extended-binary-numeric-codec-coverage
    ;; Special values round-trip cleanly.
    (dolist (special '(:numeric-nan :numeric-positive-infinity :numeric-negative-infinity))
      (let ((wire (extended-binary-numeric-output special)))
        (rove:ok (= 8 (length wire)))
        (rove:ok (eq special (extended-binary-numeric-input wire 1)))))

  ;; Regular numeric values round-trip with exact value and scale.
  (dolist (val (list (make-sql-decimal 0 0)
                     (make-sql-decimal 12345 2)
                     (make-sql-decimal -987654321 4)
                     (make-sql-decimal 1000000000000 0)
                     (make-sql-decimal 1 6)))
    (let* ((wire (extended-binary-numeric-output val))
           (decoded (extended-binary-numeric-input wire 1)))
      (rove:ok (equalp val decoded) (format nil "roundtrip ~s" val))))

  ;; Error paths: truncated, invalid sign, invalid scale, invalid digit, trailing bytes.
  (rove:ok (signals-sqlstate-p "08P01"
                               (extended-binary-numeric-input (extbin-bytes 0 0) 1)))
  (rove:ok (signals-sqlstate-p "22P03"
                               (extended-binary-numeric-input
                                (extbin-bytes (u16-to-bytes 0) (u16-to-bytes 0) (u16-to-bytes #x1234) (u16-to-bytes 0))
                                1)))
  (rove:ok (signals-sqlstate-p "22P03"
                               (extended-binary-numeric-input
                                (extbin-bytes (u16-to-bytes 0) (u16-to-bytes 0) (u16-to-bytes 0) (u16-to-bytes #x4000))
                                1)))
  (rove:ok (signals-sqlstate-p "22P03"
                               (extended-binary-numeric-input
                                (extbin-bytes (u16-to-bytes 1) (u16-to-bytes 0) (u16-to-bytes 0) (u16-to-bytes 0)
                                              (u16-to-bytes 10000))
                                1)))
  (rove:ok (signals-sqlstate-p "22P03"
                               (extended-binary-numeric-input
                                (extbin-bytes (u16-to-bytes 0) (u16-to-bytes 0) (u16-to-bytes 0) (u16-to-bytes 0) 99)
                                1))))

(rove:deftest extended-binary-temporal-codec-coverage
    ;; :date valid, min/max sentinels, out-of-range, trailing bytes, truncated.
    (rove:ok (= 0 (extended-binary-temporal-input (extbin-i32 0) :date 1)))
  (rove:ok (= +int4-min+ (extended-binary-temporal-input (extbin-i32 +int4-min+) :date 1)))
  (rove:ok (= +int4-max+ (extended-binary-temporal-input (extbin-i32 +int4-max+) :date 1)))
  (rove:ok (signals-sqlstate-p "22008"
                               (extended-binary-temporal-input (extbin-i32 (- (- +postgres-epoch-julian-day+) 1)) :date 1)))
  (rove:ok (signals-sqlstate-p "22P03"
                               (extended-binary-temporal-input (extbin-bytes (extbin-i32 0) 0) :date 1)))
  (rove:ok (signals-sqlstate-p "08P01"
                               (extended-binary-temporal-input (extbin-bytes 0 1) :date 1)))

  ;; :time and :timetz.
  (rove:ok (= 123456 (extended-binary-temporal-input (extbin-i64 123456) :time 1)))
  (rove:ok (signals-sqlstate-p "22008"
                               (extended-binary-temporal-input (extbin-i64 -1) :time 1)))
  (let ((tz (extended-binary-temporal-input
             (extbin-bytes (extbin-i64 3600000000) (extbin-i32 -3600)) :timetz 1)))
    (rove:ok (equalp (make-sql-timetz 3600000000 -3600) tz)))
  (rove:ok (signals-sqlstate-p "22009"
                               (extended-binary-temporal-input
                                (extbin-bytes (extbin-i64 0) (extbin-i32 60000)) :timetz 1)))

  ;; :timestamp / :timestamptz / :interval.
  (rove:ok (= 42 (extended-binary-temporal-input (extbin-i64 42) :timestamp 1)))
  (rove:ok (= +int8-min+ (extended-binary-temporal-input (extbin-i64 +int8-min+) :timestamptz 1)))
  (rove:ok (= +int8-max+ (extended-binary-temporal-input (extbin-i64 +int8-max+) :timestamptz 1)))
  (rove:ok (signals-sqlstate-p "22008"
                               (extended-binary-temporal-input (extbin-i64 9223371331200000000) :timestamp 1)))
  (rove:ok (equalp (make-sql-interval 3 5 1000)
                   (extended-binary-temporal-input
                    (extbin-bytes (extbin-i64 1000) (extbin-i32 5) (extbin-i32 3))
                    :interval 1))))

(rove:deftest extended-binary-array-and-scalar-codec-coverage
    ;; Bit and varbit (low 3 bits are padding and must be ignored).
    (let ((bits (extended-binary-bit-input (extbin-bytes (extbin-i32 5) #b10110111) 1)))
      (rove:ok (equal "10110" bits)))
  (rove:ok (signals-sqlstate-p "08P01"
                               (extended-binary-bit-input (extbin-bytes 0 0) 1)))
  (rove:ok (signals-sqlstate-p "22P03"
                               (extended-binary-bit-input (extbin-bytes (extbin-i32 5) #b10110000 0) 1)))

  ;; Inet IPv4 and IPv6 + errors.
  (let ((v4 (extended-binary-inet-input (extbin-bytes 2 24 0 4 192 168 1 0) 1))
        (v6 (extended-binary-inet-input
             (extbin-bytes 3 128 0 16 #(0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 1)) 1)))
    (rove:ok (equalp (make-sql-inet :address #(192 168 1 0) :prefix 24) v4))
    (rove:ok (equalp (make-sql-inet :address #(0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 1) :prefix 128) v6)))
  (rove:ok (signals-sqlstate-p "22P03"
                               (extended-binary-inet-input (extbin-bytes 9 0 0 4 0 0 0 0) 1)))
  (rove:ok (signals-sqlstate-p "22P03"
                               (extended-binary-inet-input (extbin-bytes 2 33 0 4 0 0 0 0) 1)))
  (rove:ok (signals-sqlstate-p "22P03"
                               (extended-binary-inet-input (extbin-bytes 2 24 0 5 0 0 0 0) 1)))
  (rove:ok (signals-sqlstate-p "08P01"
                               (extended-binary-inet-input (extbin-bytes 2) 1)))

  ;; Scalar dispatch in extended-binary-input.
  (rove:ok (= 42 (extended-binary-input (extbin-i32 42) :int4 1)))
  (rove:ok (= -7 (extended-binary-input (sql-integer-to-bytea -7 :int2) :int2 1)))
  (rove:ok (= 123456789012 (extended-binary-input (extbin-i64 123456789012) :int8 1)))
  (rove:ok (= 100 (extended-binary-input (extbin-i32 100) :oid 1)))
  (rove:ok (eq t (extended-binary-input (extbin-bytes 1) :bool 1)))
  (rove:ok (eq nil (extended-binary-input (extbin-bytes 0) :bool 1)))
  (rove:ok (= 65 (extended-binary-input (extbin-bytes 65) :char 1)))
  (rove:ok (= 0 (extended-binary-input (extbin-bytes) :void 1)))
  (rove:ok (signals-sqlstate-p "22P03"
                               (extended-binary-input (extbin-bytes 1) :void 1)))
  (rove:ok (equalp #(1 2 3) (extended-binary-input (extbin-bytes 1 2 3) :bytea 1)))
  (rove:ok (equal "hello" (extended-binary-input (extbin-bytes "hello") :text 1)))
  (rove:ok (equalp (make-sql-jsonb (list :object (cons "a" (make-sql-decimal 1 0))))
                   (extended-binary-input (extbin-bytes 1 "{\"a\":1}") :jsonb 1)))
  (rove:ok (signals-sqlstate-p "XX000"
                               (extended-binary-input (extbin-bytes 2 "{}") :jsonb 1)))
  (rove:ok (signals-sqlstate-p "08P01"
                               (extended-binary-input (extbin-bytes) :jsonb 1)))
  (rove:ok (signals-sqlstate-p "42622"
                               (extended-binary-input (extbin-bytes (make-string 64 :initial-element #\a)) :name 1)))
  (rove:ok (signals-sqlstate-p "0A000"
                               (extended-binary-input (extbin-bytes) :record 1)))

  ;; Real array type dispatch through extended-binary-input.
  (let ((arr (extended-binary-input
              (extbin-bytes (extbin-i32 1) (extbin-i32 0) (extbin-i32 (type-oid :int4))
                            (extbin-i32 2) (extbin-i32 1)
                            (extbin-i32 4) (extbin-i32 7)
                            (extbin-i32 4) (extbin-i32 8))
              :int4-array 1)))
    (rove:ok (equalp #(7 8) (sql-array-elements arr)))
    (rove:ok (equal '(2) (sql-array-dimensions arr)))
    (rove:ok (equal '(1) (sql-array-lower-bounds arr))))
  (rove:ok (signals-sqlstate-p "0A000"
                               (extended-binary-input
                                (extbin-bytes (extbin-i32 1) (extbin-i32 0) (extbin-i32 (type-oid :record))
                                              (extbin-i32 1) (extbin-i32 1)
                                              (extbin-i32 0))
                                :record-array 1)))
  (rove:ok (signals-sqlstate-p "42883"
                               (extended-binary-input
                                (extbin-bytes (extbin-i32 0) (extbin-i32 0) (extbin-i32 (type-oid :aclitem)))
                                :aclitem-array 1)))

  ;; Empty 0-dim int4[].
  (let ((empty (extended-binary-array-input
                (extbin-bytes (extbin-i32 0) (extbin-i32 0) (extbin-i32 (type-oid :int4)))
                :int4 1)))
    (rove:ok (zerop (length (sql-array-elements empty))))
    (rove:ok (null (sql-array-dimensions empty)))
    (rove:ok (null (sql-array-lower-bounds empty))))

  ;; 1D int4[] with a NULL element.
  (let ((arr (extended-binary-array-input
              (extbin-bytes (extbin-i32 1) (extbin-i32 1) (extbin-i32 (type-oid :int4))
                            (extbin-i32 2) (extbin-i32 1)
                            (extbin-i32 4) (extbin-i32 99)
                            (extbin-i32 -1))
              :int4 1)))
    (rove:ok (equalp (vector 99 +null+) (sql-array-elements arr)))
    (rove:ok (equal '(2) (sql-array-dimensions arr)))
    (rove:ok (equal '(1) (sql-array-lower-bounds arr))))

  ;; Valid :oidvector (0-based, 1D, non-null).
  (let ((ov (extended-binary-array-input
             (extbin-bytes (extbin-i32 1) (extbin-i32 0) (extbin-i32 (type-oid :oid))
                           (extbin-i32 2) (extbin-i32 0)
                           (extbin-i32 4) (extbin-i32 23)
                           (extbin-i32 4) (extbin-i32 25))
             :oid 1 :catalog-vector-type :oidvector)))
    (rove:ok (sql-oidvector-p ov))
    (rove:ok (equalp #(23 25) (sql-array-elements ov))))

  ;; Error paths in extended-binary-array-input.
  (rove:ok (signals-sqlstate-p "22P03"
                               (extended-binary-array-input
                                (extbin-bytes (extbin-i32 -1) (extbin-i32 0) (extbin-i32 23)) :int4 1)))
  (rove:ok (signals-sqlstate-p "54000"
                               (extended-binary-array-input
                                (extbin-bytes (extbin-i32 7) (extbin-i32 0) (extbin-i32 23)) :int4 1)))
  (rove:ok (signals-sqlstate-p "22P03"
                               (extended-binary-array-input
                                (extbin-bytes (extbin-i32 0) (extbin-i32 9) (extbin-i32 23)) :int4 1)))
  (rove:ok (signals-sqlstate-p "42804"
                               (extended-binary-array-input
                                (extbin-bytes (extbin-i32 0) (extbin-i32 0) (extbin-i32 25)) :int4 1)))
  (rove:ok (signals-sqlstate-p "42883"
                               (extended-binary-array-input
                                (extbin-bytes (extbin-i32 0) (extbin-i32 0) (extbin-i32 (type-oid :aclitem))) :aclitem 1))))
