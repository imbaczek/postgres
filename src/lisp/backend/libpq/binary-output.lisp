;;;; Binary result fields, records and arrays.

(in-package #:pg)

(defun fixed-binary-size (format)
  "The wire size need not equal typlen. For example, timetz omits alignment padding."
  (ecase format
    ((:bool :char) 1)
    (:int2 2)
    ((:int4 :float4) 4)
    ((:int8 :float8) 8)
    (:timetz 12)
    ((:interval :uuid) 16)))

(defun store-fixed-binary-field (value format buffer position)
  "Write one field into space reserved by FIXED-BINARY-SIZE, without a length word."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type fixnum position))
  (ecase format
    ((:int2 :int4 :int8) (sql-integer-to-bytea value format buffer position))
    (:bool (setf (aref buffer position) (if value 1 0)))
    (:char (setf (aref buffer position) value))
    (:float4 (store-wire-u32 buffer position (sql-float-bits value :float4)))
    (:float8 (store-wire-u64 buffer position (sql-float-bits value :float8)))
    (:timetz
     (sql-integer-to-bytea (sql-timetz-microseconds value) :int8 buffer position)
     (sql-integer-to-bytea (sql-timetz-zone-west value) :int4 buffer (+ position 8)))
    (:interval
     (sql-integer-to-bytea (sql-interval-microseconds value) :int8 buffer position)
     (sql-integer-to-bytea (sql-interval-days value) :int4 buffer (+ position 8))
     (sql-integer-to-bytea (sql-interval-months value) :int4 buffer (+ position 12)))
    (:uuid (replace buffer (sql-uuid-bytes value) :start1 position)))
  buffer)

(defun fixed-binary-octets (value format)
  "Materialize a field for a sink that may retain it beyond the current call."
  (store-fixed-binary-field value format
                            (make-array (fixed-binary-size format) :element-type '(unsigned-byte 8)) 0))

(declaim (ftype (function (t t t &optional t) (values integer (unsigned-byte 32) &optional))
                select-row-binary-write))

(defun write-data-row-value (value binary-type sink &optional (limit #x7fffffff))
  (if binary-type
      (select-row-binary-write value binary-type sink limit)
      (select-row-text-write value sink limit)))

(defun cache-data-row-value (writer format room)
  "Return owned field bytes if the writer fits this row's cache budget."
  (cond ((null format)
         (and (stringp writer)
              (<= (length writer) +small-data-row-string-limit+)
              (<= (* 4 (length writer)) room)
              (string->bytes writer)))
        ((and (not (eq format :variable)) (<= (fixed-binary-size format) room))
         (fixed-binary-octets writer format))))

(defun select-row-binary-member-write (value type format emit limit)
  "Prefix a container member once its size is known. Buffer each variable
member once so nested records never repeat the traversal of their children."
  (when (eq value +null+)
    (return-from select-row-binary-member-write (funcall emit (u32-to-bytes #xffffffff))))
  (let* ((text (eq format :text))
         (writer (if text (select-row-field-writer value type) value))
         (encoded (and format (cache-data-row-value writer (unless text format) limit))))
    (if encoded
        (progn
          (funcall emit (u32-to-bytes (length encoded)))
          (funcall emit encoded))
        (let ((parts nil))
          (flet ((keep (part) (push part parts)))
            (declare (dynamic-extent #'keep))
            (let ((size (write-data-row-value writer (unless text type) #'keep limit)))
              (funcall emit (u32-to-bytes size))
              (dolist (part (nreverse parts))
                (funcall emit part))))))))

(defun write-fixed-array-elements (elements format nullable-p emit)
  "Emit the row-major values as bounded, owned spans of length-prefixed fields.
Size at most 256 elements at once, including nullable arrays. A record writer
may hold on to every emitted span until it can prefix the array length."
  (declare (type vector elements))
  (let ((size (fixed-binary-size format)))
    (declare (type (integer 1 16) size))
    (loop for start of-type fixnum from 0 below (length elements) by 256
          for end = (min (length elements) (+ start 256))
          for count = (- end start)
          for nulls = (if nullable-p (count +null+ elements :start start :end end :test #'eq) 0)
          for length = (+ (* 4 count) (* size (- count nulls)))
          for bytes = (make-array length :element-type '(unsigned-byte 8))
          do (loop with pos of-type fixnum = 0
                   for index from start below end
                   for value = (aref elements index)
                   do (check-for-interrupts)
                      (if (eq value +null+)
                          (progn
                            (store-wire-u32 bytes pos #xffffffff)
                            (incf pos 4))
                          (progn
                            (store-wire-u32 bytes pos size)
                            (store-fixed-binary-field value format bytes (+ pos 4))
                            (incf pos (+ 4 size)))))
             (funcall emit bytes))))

(defun select-row-binary-array-write (array element-type emit limit)
  (let* ((dimensions (sql-array-dimensions array))
         (bounds (sql-array-lower-bounds array))
         (elements (sql-array-elements array))
         (nulls (find +null+ elements :test #'eq))
         (format (extended-binary-format element-type)))
    (funcall emit (u32-to-bytes (length dimensions)))
    (funcall emit (u32-to-bytes (if nulls 1 0)))
    (funcall emit (u32-to-bytes (type-oid element-type)))
    (loop for dimension in dimensions for bound in bounds
          do (funcall emit (u32-to-bytes dimension))
             (funcall emit (sql-integer-to-bytea bound :int4)))
    (if (member format '(nil :text :variable))
        (loop for value across elements
              do (check-for-interrupts)
                 (select-row-binary-member-write value element-type format emit limit))
        (write-fixed-array-elements elements format nulls emit))))

(defun select-row-binary-record-write (record emit limit)
  "Emit record_send's field count, declared field OIDs, and payloads."
  (let ((fields (sql-record-fields record))
        (values (sql-record-values record)))
    (funcall emit (u32-to-bytes (length fields)))
    (loop for field in fields for value across values
          for type = (second field)
          for oid = (if (eq type :unknown) 705 (type-oid type))
          for output-type = (if (eq type :unknown) :text type)
          for format = (extended-binary-output-format output-type)
          do (check-for-interrupts)
             (unless (and oid (or (eq value +null+)
                                  (eq output-type :aclitem)
                                  format))
               (ereport "0A000" "unsupported binary record field type ~a" type))
             (funcall emit (u32-to-bytes oid))
             (select-row-binary-member-write value output-type format emit limit))))

(defun sql-inet-send (value)
  "Encode family, prefix, inet flag, and address as in PostgreSQL network_send."
  (multiple-value-bind (address prefix) (sql-inet-parts value)
    (let* ((size (length address))
           (bytes (make-array (+ 4 size) :element-type '(unsigned-byte 8))))
      (setf (aref bytes 0) (ecase size (4 2) (16 3))
            (aref bytes 1) prefix
            (aref bytes 2) 0
            (aref bytes 3) size)
      (replace bytes address :start1 4))))

(defun report-missing-aclitem-binary-output ()
  (ereport "42883" "no binary output function available for type aclitem"))

(defun report-unsupported-data-row-format (type format)
  (if (and (= format 1) (eq type :aclitem))
      (report-missing-aclitem-binary-output)
      (error "unsupported DataRow result format")))

(defun select-row-binary-write (value type sink &optional (limit #x7fffffff))
  "Count, checksum and optionally emit a supported binary field."
  (with-checked-output (emit sink limit)
    (case type
      ((:bit :varbit)
       (let* ((count (length value))
              (packed (make-array (ceiling count 8) :element-type '(unsigned-byte 8)
                                                    :initial-element 0)))
         (emit (u32-to-bytes count))
         (emit (pack-sql-bit-bytes value packed 0))))
      (:int2vector
       (select-row-binary-array-write
        (if (sql-array-p value) value (sql-cast-value value :int2vector :int2-array -1))
        :int2 #'emit limit))
      (:oidvector (select-row-binary-array-write value :oid #'emit limit))
      (:inet (emit (sql-inet-send value)))
      (:bytea (select-row-binary-bytea-write value #'emit limit))
      (:record (select-row-binary-record-write value #'emit limit))
      ((:aclitem :aclitem-array)
       (report-missing-aclitem-binary-output))
      (:numeric (emit (extended-binary-numeric-output value)))
      (:void nil)
      (:jsonb
       (emit (vector 1))
       (select-row-text-write (select-row-field-writer value type) #'emit limit))
      (otherwise
       (let ((format (extended-binary-output-format type)))
         (case format
           (:text (select-row-text-write (select-row-field-writer value type) #'emit limit))
           (:variable
            (let ((element (sql-array-element-type type)))
              (unless element (error "unsupported binary DataRow type"))
              (select-row-binary-array-write value element #'emit limit)))
           ((nil) (error "unsupported binary DataRow type"))
           (otherwise (emit (fixed-binary-octets value format)))))))))
