;;;; Scalar codecs shared by heap attributes and array elements, and tuple-header checks.

(in-package #:pg)

(defun heap-write-name (value bytes start)
  "Copy a normalized name into a zero-filled NameData field."
  (let ((data (string->bytes value)))
    (unless (< (length data) (sql-expression-type-length :name))
      (ereport "XX000" "unclipped name datum"))
    (replace bytes data :start1 start)))

(defun heap-read-name (bytes start)
  "Read a bounded NameData field whose enclosing layout has validated its width."
  (let ((end (position 0 bytes :start start :end (+ start (sql-expression-type-length :name)))))
    (unless end (ereport "XX001" "unterminated name datum"))
    (bytes->string bytes :start start :end end)))

(declaim (inline heap-tuple-data-offset heap-read-int4))

(defun heap-tuple-data-offset (bytes start limit natts infomask)
  (let ((cursor (+ start (aref bytes (+ start +heap-tuple-hoff-off+)))))
    (unless (<= (+ start +size-of-heap-tuple-header+) cursor limit)
      (ereport "XX001" "invalid heap tuple header length"))
    (when (and (logtest infomask +heap-hasnull+)
               (> (+ start +size-of-heap-tuple-header+ (ceiling natts 8)) cursor))
      (ereport "XX001" "truncated heap null bitmap"))
    cursor))

(defun heap-read-int4 (bytes offset)
  (return-x86-page-word heap-read-int4 bytes offset 4 sb-sys:signed-sap-ref-32)
  (let ((value (page-u32 bytes offset)))
    (if (logbitp 31 value) (- value #x100000000) value)))

(declaim (inline heap-read-int8))

(defun heap-read-int8 (bytes offset)
  (return-x86-page-word heap-read-int8 bytes offset 8 sb-sys:signed-sap-ref-64)
  (let ((bits (page-u64 bytes offset)))
    (if (logbitp 63 bits) (- bits #x10000000000000000) bits)))

(declaim (inline heap-read-bool heap-read-int2 heap-read-float4 heap-read-float8
                 heap-read-timetz heap-read-interval))

(defun heap-read-bool (bytes offset)
  (not (zerop (aref bytes offset))))

(defun heap-read-int2 (bytes offset)
  (let ((value (page-u16 bytes offset)))
    (if (logbitp 15 value) (- value #x10000) value)))

(defun heap-read-float4 (bytes offset)
  (return-x86-page-word heap-read-float4 bytes offset 4 sb-sys:sap-ref-single)
  (sql-float-from-bits (page-u32 bytes offset) :float4))

(defun heap-read-float8 (bytes offset)
  (return-x86-page-word heap-read-float8 bytes offset 8 sb-sys:sap-ref-double)
  (sql-float-from-bits (page-u64 bytes offset) :float8))

(defun heap-read-timetz (bytes offset)
  (make-sql-timetz (heap-read-int8 bytes offset) (heap-read-int4 bytes (+ offset 8))))

(defun heap-read-interval (bytes offset)
  (make-sql-interval (heap-read-int4 bytes (+ offset 12))
                     (heap-read-int4 bytes (+ offset 8))
                     (heap-read-int8 bytes offset)))

(defun heap-encode-bit-payload (bits)
  "Store the little-endian bit count followed by PostgreSQL's MSB-first bytes."
  (let* ((count (length bits))
         (payload (make-array (+ 4 (ceiling count 8)) :element-type '(unsigned-byte 8)
                                                      :initial-element 0)))
    (page-set-u32 payload 0 count)
    (pack-sql-bit-bytes bits payload 4)))

(defun heap-decode-bit-payload (payload)
  (let ((count (when (>= (length payload) 4) (page-u32 payload 0))))
    (unless (and count (<= count +sql-bit-max-input-length+)
                 (= (length payload) (+ 4 (ceiling count 8))))
      (ereport "XX001" "invalid stored bit string length"))
    (unpack-sql-bit-bytes payload 4 count)))

(defun heap-encode-inet-payload (value)
  "Encode PostgreSQL's family, prefix length and address varlena payload."
  (multiple-value-bind (address prefix) (sql-inet-parts value)
    (let ((payload (make-array (+ 2 (length address)) :element-type '(unsigned-byte 8))))
      (setf (aref payload 0) (if (= (length address) 4) 2 3)
            (aref payload 1) prefix)
      (replace payload address :start1 2))))

(defun heap-decode-inet-payload (payload)
  "Validate and decode an IPv4 or IPv6 heap value."
  (let ((width (and (>= (length payload) 2)
                    (case (aref payload 0) (2 4) (3 16)))))
    (unless (and width (= (length payload) (+ 2 width))
                 (<= (aref payload 1) (* 8 width)))
      (ereport "XX001" "invalid stored inet payload"))
    (make-sql-inet :address (subseq payload 2) :prefix (aref payload 1))))
