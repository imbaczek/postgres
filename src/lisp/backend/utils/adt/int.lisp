;;;; Binary integer fields and casts between SQL integers and bytea.

(in-package #:pg)

(defun sql-integer-byte-width (type)
  (ecase type (:int2 2) (:int4 4) (:int8 8)))

(defun read-wire-integer (bytes offset type)
  "Read a complete signed field after the caller has checked its length."
  (declare (type fixnum offset))
  (with-wire-octets (data bytes)
    (declare (inline bytes-to-u16 bytes-to-u32))
    (ecase type
      (:int2 (signed-word-value (bytes-to-u16 data offset) 16))
      (:int4 (signed-word-value (bytes-to-u32 data offset) 32))
      (:int8 (signed-word-value (bytes-to-u64 data offset) 64)))))

(defun sql-integer-to-bytea (value type &optional destination (start 0))
  "Write the low bits of VALUE in network order for a cast or a result field.
Float and LSN senders also pass unsigned bit patterns here."
  (let ((out (or destination
                 (make-array (sql-integer-byte-width type) :element-type '(unsigned-byte 8)))))
    (declare (type (simple-array (unsigned-byte 8) (*)) out) (type fixnum start))
    (ecase type
      (:int2 (store-wire-u16 out start (ldb (byte 16 0) value)))
      (:int4 (store-wire-u32 out start (ldb (byte 32 0) value)))
      (:int8 (store-wire-u64 out start (ldb (byte 64 0) value))))
    out))

(defun sql-bytea-to-integer (value type)
  "Match bytea_intN. Only a full-width input can have a sign bit."
  (let ((size (sql-integer-byte-width type))
        (length (length value)))
    (cond ((= length size) (read-wire-integer value 0 type))
          ((> length size)
           (ereport "22003" "~a out of range"
                    (ecase type (:int2 "smallint") (:int4 "integer") (:int8 "bigint"))))
          (t
           (loop with n of-type (unsigned-byte 56) = 0
                 for byte across value
                 do (setf n (+ (ash n 8) byte))
                 finally (return n))))))
