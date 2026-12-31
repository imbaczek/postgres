;;;; Build complete DataRow frames in an owned or borrowed buffer.

(in-package #:pg)

(defvar *select-result-formats* nil
  "Optional per-column PostgreSQL result format codes for SELECT rows.")

(declaim (inline finish-select-data-row try-store-integer-text))

(defun finish-select-data-row (buffer start position width)
  "Fill the reserved DataRow header after all fields fit. Return the exclusive end."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type fixnum start position width))
  (setf (aref buffer start) (char-code #\D))
  (store-wire-u16 buffer (+ start 5) (ldb (byte 16 0) width))
  (store-wire-u32 buffer (1+ start) (- position start 1))
  position)

(declaim (inline select-field-format))

(defun select-field-format (type index)
  "Validate the requested format even for NULL. Reuse the text writer when
binary output has identical bytes, as it does for textsend and json_send."
  (when *select-result-formats*
    (let ((code (aref *select-result-formats* index)))
      (unless (zerop code)
        (let ((format (and (= code 1) (extended-binary-output-format type))))
          (unless format (report-unsupported-data-row-format type code))
          (unless (eq format :text) format))))))

(defconstant +data-row-cache-limit+ 65536
  "Bound storage retained between preflight and delivery of a single DataRow.")

(defstruct data-row-field
  "A NIL length denotes SQL NULL. Otherwise keep either owned octets or the
writer and checksum needed to validate a second pass. A binary writer is the
original datum, which may be NIL for false."
  length
  octets
  writer
  binary-type
  checksum)

(defun preflight-data-row-field (value type format room)
  "Encode small fields once. Keep large fields repeatable without retaining their output."
  (when (eq value +null+)
    (return-from preflight-data-row-field (make-data-row-field)))
  (let* ((writer (if format value (select-row-field-writer value type)))
         (encoded (cache-data-row-value writer format room)))
    (if encoded
        (make-data-row-field :length (length encoded) :octets encoded)
        (let ((binary-type (and format type)))
          (multiple-value-bind (length checksum)
              (write-data-row-value writer binary-type nil)
            (when (> length #x7fffffff) (error "DataRow field too large"))
            (make-data-row-field :length length :writer writer
                                 :binary-type binary-type :checksum checksum))))))

(defun preflight-select-data-row (values targets)
  "Plan a complete frame before writing any bytes to the frontend."
  (let* ((width (length targets))
         (size (+ 6 (* 4 width)))
         (room +data-row-cache-limit+)
         (encoded-p t)
         (fields (make-array width)))
    (loop for value across values for target in targets for index from 0
          for type = (getf target :type)
          for format = (select-field-format type index)
          for field = (preflight-data-row-field value type format room)
          for length = (data-row-field-length field)
          do (setf (aref fields index) field)
             (when length
               (incf size length)
               (if (data-row-field-octets field)
                   (decf room length)
                   (setf encoded-p nil))))
    (when (> size #x7fffffff) (error "DataRow frame too large"))
    (values fields size (and encoded-p (<= size +data-row-cache-limit+)))))

(defun emit-data-row-field (field emit)
  "Replay a preflighted field, checking its length and contents before frame completion."
  (let ((length (data-row-field-length field))
        (bytes (data-row-field-octets field)))
    (funcall emit (u32-to-bytes (or length #xffffffff)))
    (cond (bytes (funcall emit bytes))
          (length
           (multiple-value-bind (actual checksum)
               (write-data-row-value (data-row-field-writer field)
                                     (data-row-field-binary-type field) emit length)
             (unless (and (= length actual) (= checksum (data-row-field-checksum field)))
               (error "DataRow field changed during output")))))))

(defun make-select-data-row-frame (size fields)
  "Assemble preflighted octets. SIZE includes the length word but excludes the type byte."
  (declare (type fixnum size) (type simple-vector fields))
  (let ((frame (make-array (1+ size) :element-type '(unsigned-byte 8)))
        (position 7))
    (declare (type fixnum position))
    (loop for field across fields
          for octets = (data-row-field-octets field)
          do (store-wire-u32 frame position (or (data-row-field-length field) #xffffffff))
             (incf position 4)
             (when octets
               (replace frame octets :start1 position)
               (incf position (length octets))))
    (finish-select-data-row frame 0 position (length fields))
    frame))

(defconstant +single-field-data-row-overhead+ 11
  "Bytes for the message type, frame length, field count and single field length.")

(defun encode-select-data-row-span (bytes begin end buffer start)
  "Encode a single validated octet span as a DataRow, or return NIL without writing."
  (declare (type (simple-array (unsigned-byte 8) (*)) bytes buffer)
           (type fixnum begin end start)
           (optimize (speed 3)))
  (let* ((size (- end begin))
         (payload (+ start +single-field-data-row-overhead+))
         (next (+ payload size)))
    (when (<= next (length buffer))
      (replace buffer bytes :start1 payload :start2 begin :end2 end)
      (store-wire-u32 buffer (+ start 7) size)
      (finish-select-data-row buffer start next 1))))

(defun place-wire-decimal-point (buffer first point end digits)
  "Insert a decimal point before the fraction in right-aligned ASCII digits.
FIRST excludes any sign. POINT has room for at least one integral digit."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type fixnum first point end digits))
  (if (<= (- end digits) point)
      (replace buffer buffer :start1 first :end1 point :start2 (1+ first) :end2 (1+ point))
      (fill buffer (char-code #\0) :start first :end (- end digits)))
  (setf (aref buffer point) (char-code #\.)))

(defun try-store-fixed-decimal (coefficient scale buffer start)
  "Write a signed coefficient with nonnegative SCALE fractional places.
Return NIL without writing if the magnitude or the field exceeds capacity."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type fixnum start))
  (let ((magnitude (abs coefficient)))
    (when (typep magnitude '(unsigned-byte 64))
      (let* ((digits (wire-integer-size magnitude))
             (first (+ start (if (minusp coefficient) 1 0)))
             (point (+ first (max 1 (- digits scale))))
             (end (if (zerop scale) point (+ point 1 scale))))
        (when (<= end (length buffer))
          (when (minusp coefficient) (setf (aref buffer start) (char-code #\-)))
          (store-wire-integer magnitude buffer end)
          (when (plusp scale)
            (place-wire-decimal-point buffer first point end digits))
          end)))))

(defun try-store-numeric-text (value buffer start)
  "Use the wire integer writer for finite coefficients of up to 64 bits.
Unlike SQL-NUMERIC-OUTPUT this writes directly into a bounded DataRow.
Return NIL without writing for special values, larger magnitudes or short buffers."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type fixnum start))
  (when (or (integerp value) (sql-decimal-p value))
    (try-store-fixed-decimal (sql-numeric-coefficient value) (sql-numeric-scale value) buffer start)))

(defun try-store-float-text (value type buffer start)
  "Emit digits directly without constructing a complete fixed-point field string.
Use the complete ASCII spelling for other formats. Leave short buffers untouched."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type fixnum start))
  (multiple-value-bind (text position negative-p)
      (sql-float-output-parts value type (session-extra-float-digits))
    (when (integerp text)
      (return-from try-store-float-text (try-store-fixed-decimal text position buffer start)))
    (unless position
      (return-from try-store-float-text (try-copy-ascii-string-to-octets text buffer start (length buffer))))
    (let* ((digits (length text))
           (first (+ start (if negative-p 1 0)))
           (point (+ first (max 1 position)))
           (end (if (< position digits) (+ point 1 (- digits position)) point)))
      (when (<= end (length buffer))
        (when negative-p (setf (aref buffer start) (char-code #\-)))
        (if (< position digits)
            (progn
              (try-copy-ascii-string-to-octets text buffer (- end digits) end)
              (place-wire-decimal-point buffer first point end digits))
            (progn
              (try-copy-ascii-string-to-octets text buffer first end)
              (fill buffer (char-code #\0) :start (+ first digits) :end end)))
        end))))

(defun try-store-integer-text (value buffer position)
  "Return the end of the signed integer text, or NIL if it would exceed BUFFER."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type (signed-byte 64) value) (type fixnum position))
  (let ((end (+ position (wire-integer-size value))))
    (when (<= end (length buffer))
      (store-wire-integer value buffer end)
      end)))

(defun try-store-uuid-text (value buffer position)
  "Use the common UUID spelling only if the entire field fits."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type fixnum position))
  (when (<= (+ position +sql-uuid-text-size+) (length buffer))
    (write-sql-uuid-text value buffer position)))

(defun encode-integer-text-data-row (row buffer start)
  "Encode a row whose batch has a known integer text layout.
The generic encoder also inspects target plists and formats per field.
NIL leaves scratch at and after START unspecified for the generic retry."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type fixnum start) (optimize (speed 3)))
  (let ((position (+ start 7)))
    (declare (type fixnum position))
    (when (> position (length buffer)) (return-from encode-integer-text-data-row nil))
    (loop for value across row
          for offset = position
          do (incf position 4)
             (when (> position (length buffer)) (return-from encode-integer-text-data-row nil))
             (if (eq value +null+)
                 (store-wire-u32 buffer offset #xffffffff)
                 (let ((end (and (typep value '(signed-byte 64))
                                 (try-store-integer-text value buffer position))))
                   (unless end (return-from encode-integer-text-data-row nil))
                   (store-wire-u32 buffer offset (- end position))
                   (setf position end))))
    (finish-select-data-row buffer start position (length row))))

(defun try-store-jsonb-field (value binary-p buffer start)
  "Render once into private frame space. The caller publishes only complete rows.
A field that outgrows BUFFER can still use the checked streaming writer."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type fixnum start))
  (let ((position start) (limit (length buffer)) (root (sql-jsonb-value value)))
    (declare (type fixnum position))
    (when binary-p
      (when (>= position limit) (return-from try-store-jsonb-field nil))
      (setf (aref buffer position) 1)
      (incf position))
    ;; Don't re-render a wide string when the frame writer retries after a drain.
    (when (and (stringp root)
               (> (length root) (min +small-data-row-string-limit+ (- limit position 2))))
      (return-from try-store-jsonb-field nil))
    (flet ((emit (octets)
             (let ((end (+ position (length octets))))
               (when (> end limit) (return-from try-store-jsonb-field nil))
               (replace buffer octets :start1 position)
               (setf position end))))
      (with-utf8-output (out #'emit :capacity 128)
        (sql-jsonb-write value out)))
    position))

(defun encode-small-select-data-row (values targets buffer &optional (start 0))
  "Build a bounded text or binary DataRow at START in BUFFER and return its exclusive end.
Return NIL when a field needs the streaming encoder or the frame cannot fit."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type fixnum start))
  (let ((position (+ start 7))
        (width (length targets))
        (limit (length buffer)))
    (declare (type fixnum position))
    (when (< limit position) (return-from encode-small-select-data-row nil))
    (loop for value across values for target in targets for index from 0
          for type = (getf target :type)
          for format = (select-field-format type index)
          do (let ((length-offset position))
               (incf position 4)
               (when (> position limit) (return-from encode-small-select-data-row nil))
               (labels ((emit (octets)
                          (let ((end (+ position (length octets))))
                            (when (> end limit)
                              (return-from encode-small-select-data-row nil))
                            (replace buffer octets :start1 position)
                            (setf position end)))
                        (emit-string (string)
                          (let ((end (try-copy-utf8-string-to-octets string buffer position limit)))
                            (if end (setf position end) (emit (string->bytes string))))))
                 (cond
                   ((eq value +null+))
                   ((eq type :jsonb)
                    (let ((end (try-store-jsonb-field value format buffer position)))
                      (unless end (return-from encode-small-select-data-row nil))
                      (setf position end)))
                   ((and (null format) (member type '(:int2 :int4 :int8))
                         (typep value '(signed-byte 64)))
                    (let ((end (try-store-integer-text value buffer position)))
                      (unless end (return-from encode-small-select-data-row nil))
                      (setf position end)))
                   ((and (null format) (member type '(:float4 :float8)))
                    (let ((end (try-store-float-text value type buffer position)))
                      (unless end (return-from encode-small-select-data-row nil))
                      (setf position end)))
                   ((null format)
                    (let ((end (case type
                                 (:numeric (try-store-numeric-text value buffer position))
                                 (:uuid (try-store-uuid-text value buffer position)))))
                      (if end
                          (setf position end)
                          (let ((writer (select-row-field-writer value type)))
                            (cond ((and (stringp writer) (<= (length writer) +small-data-row-string-limit+))
                                   (emit-string writer))
                                  ((typep writer '(vector (unsigned-byte 8)))
                                   (emit writer))
                                  (t (return-from encode-small-select-data-row nil)))))))
                   ((not (eq format :variable))
                    (let ((end (+ position (fixed-binary-size format))))
                      (when (> end limit) (return-from encode-small-select-data-row nil))
                      (store-fixed-binary-field value format buffer position)
                      (setf position end)))
                   ;; Raw binary text already has a byte count. Only the frame
                   ;; capacity matters after a spill turns characters into octets.
                   ((and (member type '(:text :varchar))
                         (typep value '(vector (unsigned-byte 8))))
                    (emit value))
                   ((and (member type '(:text :varchar :name)) (<= (length value) +small-data-row-string-limit+))
                    (let ((writer (select-row-field-writer value type)))
                      (if (stringp writer) (emit-string writer) (emit writer))))
                   ((eq type :bytea)
                    (check-type value (vector (unsigned-byte 8)))
                    (emit value))
                   (t (return-from encode-small-select-data-row nil))))
               (store-wire-u32 buffer length-offset
                               (if (eq value +null+) #xffffffff
                                   (- position length-offset 4)))))
    (finish-select-data-row buffer start position width)))

(declaim (inline check-select-data-row-layout))

(defun check-select-data-row-layout (values width)
  (unless (and (= (length values) width) (<= width #xffff))
    (error "invalid DataRow width"))
  (when (and *select-result-formats* (/= (length *select-result-formats*) width))
    (error "DataRow result format count mismatch")))
