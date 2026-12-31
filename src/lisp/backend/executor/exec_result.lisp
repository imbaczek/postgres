;;;; exec_result.lisp -- Result column metadata and PostgreSQL DataRow encoding.

(in-package #:pg)

(defun target->result-column (target)
  (let* ((whole-row (expression-named-row-metadata (getf target :expr)))
         (oid (or (expression-named-row-type-oid (getf target :expr)) (type-oid (getf target :type))))
         (table-oid (or (getf whole-row :table-oid) (getf target :table-oid))))
    (make-result-column :name (getf target :name)
                        :table-oid table-oid
                        :attnum (if whole-row 0 (sql-result-column-attnum table-oid (getf target :attnum)))
                        :type-oid oid
                        :typlen (sql-expression-type-length (getf target :type))
                        :typmod (getf target :typmod)
                        :format 0)))

(defun select-write-bytea-text (out bytes format)
  "Write PostgreSQL bytea text in bounded ASCII blocks."
  (check-type bytes (vector (unsigned-byte 8)))
  (if (string= format "escape")
      (write-sql-bytea-escape out bytes)
      (let* ((size (length bytes))
             (buffer (make-string (min 4096 (* 2 size)) :element-type 'base-char)))
        (write-char #\\ out)
        (write-char #\x out)
        (loop for start from 0 below size by 2048
              for end = (min size (+ start 2048))
              do (fill-sql-bytea-hex-span bytes start end buffer 0)
                 (write-string buffer out :end (* 2 (- end start)))))))

(defun select-row-field-writer (value type)
  "Return text, raw text octets, a repeatable writer, or NIL for SQL NULL."
  (cond ((eq value +null+) nil)
        ((and (member type '(:text :varchar)) (typep value '(vector (unsigned-byte 8)))) value)
        ((eq type :bytea)
         (let ((format (or (session-extra-setting-value "bytea_output") "hex")))
           (if (<= (length value) 256)
               (sql-bytea-output value format)
               (lambda (out) (select-write-bytea-text out value format)))))
        ((eq type :jsonb) (lambda (out) (sql-jsonb-write value out)))
        (t (let ((text (value->text value type)))
             (unless (stringp text) (error "invalid DataRow field"))
             text))))

(defun select-row-utf8-write (writer sink &optional (limit #x7fffffff))
  "Preflight or deliver a text field within the DataRow's signed length limit."
  (write-checked-utf8 writer sink limit))

(defvar *select-result-formats* nil
  "Optional per-column PostgreSQL result format codes for SELECT rows.")

(defvar *select-suppress-description* nil)

(defvar *select-expected-result-columns* nil)

(defvar *select-frontend-output-p* nil
  "True while a read-only SELECT sends result rows to its frontend.
Only frontend I/O, not row construction, may park standby replay admission.")

(defmacro with-select-frontend-write ((stream) &body body)
  "Pair a standby SELECT socket park with its ClientWrite timing.
The generic wait wrapper also covers non-SELECT writes; this narrower scope
starts the wait after row encoding and ends it before admission is restored."
  (let ((output-stream (gensym "SELECT-STREAM-")))
    `(let ((,output-stream ,stream))
       (flet ((write-now ()
                (with-backend-client-write-wait (,output-stream) ,@body)))
         (declare (dynamic-extent #'write-now))
         (call-with-select-frontend-write ,output-stream #'write-now)))))

(defun select-row-binary-bytea-write (value sink &optional (limit #x7fffffff))
  "Count, checksum and optionally emit a bytea value in bounded blocks."
  (check-type value (vector (unsigned-byte 8)))
  (with-checked-output (emit sink limit)
    (cond ((zerop (length value)))
          ((<= (length value) 65536) (emit value))
          (t (loop for start from 0 below (length value) by 65536
                   do (emit (subseq value start (min (length value) (+ start 65536)))))))))

(defconstant +select-data-row-buffer-size+ 4096)

(defconstant +small-data-row-string-limit+ (floor +select-data-row-buffer-size+ 4)
  "An unescaped string of this many characters fits in one UTF-8 staging block.")

(defun select-row-text-write (writer sink &optional (limit #x7fffffff))
  (cond ((and (stringp writer) (<= (length writer) +small-data-row-string-limit+))
         ;; A short rendered string needs at most 4 KiB of UTF-8. Encode it
         ;; directly to avoid allocating the staging stream's character buffer.
         (select-row-binary-bytea-write (string->bytes writer) sink limit))
        ((stringp writer)
         (select-row-utf8-write (lambda (out) (write-string writer out)) sink limit))
        ((typep writer '(vector (unsigned-byte 8)))
         (select-row-binary-bytea-write writer sink limit))
        (t (select-row-utf8-write writer sink limit))))

(defun select-row-binary-member-write (value type emit limit)
  "Emit one length-prefixed container member after its payload passes preflight."
  (if (eq value +null+)
      (funcall emit (u32-to-bytes #xffffffff))
      (let* ((parts nil)
             (size (select-row-binary-write value type (lambda (part) (push part parts)) limit)))
        (funcall emit (u32-to-bytes size))
        (dolist (part (nreverse parts))
          (funcall emit part)))))

(defun select-row-binary-array-write (array element-type emit limit)
  (let ((dimensions (sql-array-dimensions array))
        (bounds (sql-array-lower-bounds array))
        (elements (sql-array-elements array)))
    (funcall emit (u32-to-bytes (length dimensions)))
    (funcall emit (u32-to-bytes (if (find +null+ elements :test #'eq) 1 0)))
    (funcall emit (u32-to-bytes (type-oid element-type)))
    (loop for dimension in dimensions for bound in bounds
          do (funcall emit (u32-to-bytes dimension))
             (funcall emit (sql-integer-to-bytea bound :int4)))
    (loop for value across elements
          do (check-for-interrupts)
             (select-row-binary-member-write value element-type emit limit))))

(defun select-row-binary-record-write (record emit limit)
  "Emit record_send's field count, declared field OIDs, and payloads."
  (let ((fields (sql-record-fields record))
        (values (sql-record-values record)))
    (funcall emit (u32-to-bytes (length fields)))
    (loop for field in fields for value across values
          for type = (second field)
          for oid = (if (eq type :unknown) 705 (type-oid type))
          for output-type = (if (eq type :unknown) :text type)
          do (check-for-interrupts)
             (unless (and oid (or (eq value +null+)
                                  (eq output-type :aclitem)
                                  (extended-binary-output-type-p output-type)))
               (ereport "0A000" "unsupported binary record field type ~a" type))
             (funcall emit (u32-to-bytes oid))
             (select-row-binary-member-write value output-type emit limit))))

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
      (:bool (emit (if value #(1) #(0))))
      (:char (emit (vector value)))
      ((:int2 :int4 :int8) (emit (sql-integer-to-bytea value type)))
      (:float4 (emit (u32-to-bytes (sql-float-bits value type))))
      (:float8 (emit (sql-integer-to-bytea (sql-float-bits value type) :int8)))
      (:date (emit (sql-integer-to-bytea value :int4)))
      ((:time :timestamp :timestamptz :pg-lsn :oid8 :xid8) (emit (sql-integer-to-bytea value :int8)))
      ((:bit :varbit)
       (let* ((count (length value))
              (packed (make-array (ceiling count 8) :element-type '(unsigned-byte 8)
                                                    :initial-element 0)))
         (emit (u32-to-bytes count))
         (emit (pack-sql-bit-bytes value packed 0))))
      (:timetz
       (emit (sql-integer-to-bytea (sql-timetz-microseconds value) :int8))
       (emit (sql-integer-to-bytea (sql-timetz-zone-west value) :int4)))
      (:interval
       (emit (sql-integer-to-bytea (sql-interval-microseconds value) :int8))
       (emit (sql-integer-to-bytea (sql-interval-days value) :int4))
       (emit (sql-integer-to-bytea (sql-interval-months value) :int4)))
      ((:oid :xid :regclass :regtype :regnamespace :regcollation :regproc :regprocedure :regoperator) (emit (u32-to-bytes value)))
      (:int2vector
       (select-row-binary-array-write
        (if (sql-array-p value) value (sql-cast-value value :int2vector :int2-array -1))
        :int2 #'emit limit))
      (:oidvector (select-row-binary-array-write value :oid #'emit limit))
      (:uuid (emit (sql-uuid-bytes value)))
      (:inet (emit (sql-inet-send value)))
      (:bytea (select-row-binary-bytea-write value #'emit limit))
      (:record (select-row-binary-record-write value #'emit limit))
      ((:aclitem :aclitem-array)
       (report-missing-aclitem-binary-output))
      (:numeric (emit (extended-binary-numeric-output value)))
      (:void nil)
      ((:text :varchar :name :cstring :json :jsonb :pg-node-tree)
       (when (eq type :jsonb) (emit (vector 1)))
       (select-row-text-write (select-row-field-writer value type) #'emit limit))
      (otherwise
       (let ((element (sql-array-element-type type)))
         (if (and element (extended-binary-type-p element))
             (select-row-binary-array-write value element #'emit limit)
             (error "unsupported binary DataRow type")))))))

(defun make-select-data-row-frame (size width fields)
  "Build a DataRow from fields fully encoded during preflight.
SIZE includes the four-byte length word and excludes the message type byte."
  (declare (type fixnum size))
  (let ((frame (make-array (1+ size) :element-type '(unsigned-byte 8)))
        (position 1))
    (declare (type fixnum position))
    (flet ((put-integer (value bytes)
             (declare (type (unsigned-byte 32) value) (type fixnum bytes))
             (loop for shift from (* 8 (1- bytes)) downto 0 by 8
                   do (setf (aref frame position) (ldb (byte 8 shift) value))
                      (incf position))))
      (setf (aref frame 0) (char-code #\D))
      (put-integer size 4)
      (put-integer width 2)
      (dolist (field fields)
        (let ((octets (fifth field)))
          (put-integer (or (second field) #xffffffff) 4)
          (when octets
            (replace frame octets :start1 position)
            (incf position (length octets))))))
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
      (setf (aref buffer start) (char-code #\D)
            (aref buffer (+ start 5)) 0
            (aref buffer (+ start 6)) 1)
      (store-wire-u32 buffer (+ start 1) (+ size 10))
      (store-wire-u32 buffer (+ start 7) size)
      next)))

(defun try-encode-small-binary-field (value type buffer position limit)
  "Copy a binary field in chunks, returning its end or NIL if it exceeds LIMIT.
Keep the callback here so the common DataRow paths can keep their buffer
position in a local variable."
  (block overflow
    (select-row-binary-write value type
                             (lambda (octets)
                               (let ((end (+ position (length octets))))
                                 (when (> end limit) (return-from overflow nil))
                                 (replace buffer octets :start1 position)
                                 (setf position end))))
    position))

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

(declaim (inline finish-select-data-row try-store-integer-text))

(defun finish-select-data-row (buffer start position width)
  "Fill the reserved DataRow header after all fields fit. Return the exclusive end."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type fixnum start position width))
  (setf (aref buffer start) (char-code #\D)
        (aref buffer (+ start 5)) (ldb (byte 8 8) width)
        (aref buffer (+ start 6)) (ldb (byte 8 0) width))
  (store-wire-u32 buffer (1+ start) (- position start 1))
  position)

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
          for format = (if *select-result-formats* (aref *select-result-formats* index) 0)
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
                   ((and (/= format 0) (not (and (= format 1) (extended-binary-output-type-p type))))
                    (report-unsupported-data-row-format type format))
                   ((eq value +null+))
                   ((eq type :jsonb)
                    (let ((end (try-store-jsonb-field value (= format 1) buffer position)))
                      (unless end (return-from encode-small-select-data-row nil))
                      (setf position end)))
                   ((and (= format 0) (member type '(:int2 :int4 :int8))
                         (typep value '(signed-byte 64)))
                    (let ((end (try-store-integer-text value buffer position)))
                      (unless end (return-from encode-small-select-data-row nil))
                      (setf position end)))
                   ((and (= format 0) (member type '(:float4 :float8)))
                    (let ((end (try-store-float-text value type buffer position)))
                      (unless end (return-from encode-small-select-data-row nil))
                      (setf position end)))
                   ((= format 0)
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
                   ((member type '(:int2 :int4 :int8))
                    (let ((end (+ position (sql-integer-byte-width type))))
                      (when (> end limit) (return-from encode-small-select-data-row nil))
                      (sql-integer-to-bytea value type buffer position)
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
                   ((member type '(:bool :char :float4 :float8 :date
                                   :time :timestamp :timestamptz :timetz :interval
                                   :pg-lsn :oid8 :xid8 :oid :xid :regclass :regtype :regnamespace :regcollation :regproc :regprocedure :regoperator :uuid))
                    (let ((end (try-encode-small-binary-field value type buffer position limit)))
                      (unless end (return-from encode-small-select-data-row nil))
                      (setf position end)))
                   (t (return-from encode-small-select-data-row nil))))
               (store-wire-u32 buffer length-offset
                               (if (eq value +null+) #xffffffff
                                   (- position length-offset 4)))))
    (finish-select-data-row buffer start position width)))

(defun write-frontend-frame-buffer (stream buffer end flush-p)
  "Write BUFFER through END and optionally flush STREAM.
END can be zero for a flush alone. Close STREAM if transmission fails."
  (when (backend-frontend-output-suppressed-p stream)
    (return-from write-frontend-frame-buffer nil))
  (let ((complete nil))
    (sb-sys:without-interrupts
      (unwind-protect
           (sb-sys:with-local-interrupts
             (with-select-frontend-write (stream)
               (when (plusp end) (write-sequence buffer stream :end end))
               (when flush-p (force-output stream)))
             (setf complete t))
        (unless complete (ignore-errors (close stream :abort t)))))))

(defmacro with-frontend-frame-batch ((stream buffer used drain) &body body)
  "Keep complete frames in BUFFER through USED until (DRAIN flush-p).
STREAM and BUFFER name lexical variables. BUFFER may be allocated lazily.
Drain before any other message to this stream and even on a later row error."
  (let ((outer (gensym "OUTER")) (before (gensym "BEFORE")))
    `(let ((,used 0) (,outer *before-frontend-message*))
       (labels ((,drain (flush-p)
                  ;; The writer closes on failure. Never retry a partially sent run.
                  (sb-sys:without-interrupts
                    (let ((end ,used))
                      (setf ,used 0)
                      (sb-sys:allow-with-interrupts
                        (write-frontend-frame-buffer ,stream ,buffer end flush-p)))))
                (,before (destination)
                  (when ,outer (funcall ,outer destination))
                  (when (and (eq ,stream destination) (plusp ,used)) (,drain nil))))
         (declare (dynamic-extent #',before))
         (when ,outer (funcall ,outer ,stream))
         (let ((*before-frontend-message* #',before))
           (unwind-protect (progn ,@body)
             (when (plusp ,used) (,drain nil))))))))

(declaim (inline check-select-data-row-layout))

(defun check-select-data-row-layout (values width)
  (unless (and (= (length values) width) (<= width #xffff))
    (error "invalid DataRow width"))
  (when (and *select-result-formats* (/= (length *select-result-formats*) width))
    (error "DataRow result format count mismatch")))

(defun send-select-data-row (stream values targets &optional (flush-p t) frame-buffer)
  "Preflight every field, then write a DataRow.
FRAME-BUFFER, when supplied, is reusable scratch for small frames.
Small encoded frames may stay in the stream buffer when FLUSH-P is false.
Large fields are emitted in chunks and checked against their preflight values.
Close the stream on a failed write, since a partial frame cannot be retried."
  (check-select-data-row-layout values (length targets))
  (when frame-buffer
    (let ((end (encode-small-select-data-row values targets frame-buffer)))
      (when end
        (write-frontend-frame-buffer stream frame-buffer end flush-p)
        (return-from send-select-data-row (values)))))
  (let ((fields nil) (size (+ 6 (* 4 (length targets)))) (cached-bytes 0)
                     (all-encoded-p t))
    (loop for value across values for target in targets for index from 0
          for format = (if *select-result-formats* (aref *select-result-formats* index) 0)
          for binary = (= format 1)
          for type = (getf target :type)
          for writer = (if (and binary (not (eq value +null+))) (cons value type)
                           (select-row-field-writer value type))
          ;; Materialize small, already-rendered fields once. Large fields still
          ;; stream in bounded chunks and validate the second pass.
          for encoded = (and (stringp writer) (<= (length writer) +small-data-row-string-limit+)
                             (<= (+ cached-bytes (* 4 (length writer))) 65536)
                             (string->bytes writer))
          do (cond (encoded (incf cached-bytes (length encoded)))
                   (writer (setf all-encoded-p nil)))
             (unless (or (= format 0) (and binary (extended-binary-output-type-p type)))
               (report-unsupported-data-row-format type format))
             (multiple-value-bind (length checksum)
                 (cond ((null writer) (values nil nil))
                       (encoded (length encoded))
                       (binary (select-row-binary-write (car writer) (cdr writer) nil))
                       (t (select-row-text-write writer nil)))
               (when (and length (> length #x7fffffff)) (error "DataRow field too large"))
               (when length (incf size length))
               (push (list writer length checksum binary encoded) fields)))
    (when (> size #x7fffffff) (error "DataRow frame too large"))
    (setf fields (nreverse fields))
    (let ((complete nil) (last-byte nil)
                         (frame (and all-encoded-p (<= size 65536)
                                     (make-select-data-row-frame size (length targets) fields))))
      (labels ((emit (octets)
                 (when (plusp (length octets))
                   (with-select-frontend-write (stream)
                     (when last-byte (write-byte last-byte stream))
                     (when (> (length octets) 1)
                       (write-sequence octets stream :end (1- (length octets)))))
                   (setf last-byte (aref octets (1- (length octets)))))))
        (sb-sys:without-interrupts
          (unwind-protect
               (sb-sys:with-local-interrupts
                 (if frame
                     (with-select-frontend-write (stream)
                       (write-sequence frame stream))
                     (progn
                       (emit (vector (char-code #\D)))
                       (emit (u32-to-bytes size))
                       (emit (u16-to-bytes (length targets)))
                       (dolist (field fields)
                         (destructuring-bind (writer length checksum binary encoded) field
                           (emit (u32-to-bytes (if writer length #xffffffff)))
                           (cond (encoded (emit encoded))
                                 (writer
                                  (multiple-value-bind (actual actual-checksum)
                                      (if binary (select-row-binary-write (car writer) (cdr writer) #'emit length)
                                          (select-row-text-write writer #'emit length))
                                    (unless (and (= length actual) (= checksum actual-checksum))
                                      (error "DataRow field changed during output")))))))
                       (unless last-byte (error "empty DataRow frame"))
                       (with-select-frontend-write (stream)
                         (write-byte last-byte stream))))
                 (when (or flush-p (null frame))
                   (with-select-frontend-write (stream)
                     (force-output stream)))
                 (setf complete t))
            (unless complete (ignore-errors (close stream :abort t))))))))
  (values))

(defun send-select-row (stream row targets &optional (flush-p t) frame-buffer)
  (send-select-data-row stream (car row) targets flush-p frame-buffer))

(defvar *select-data-row-buffer-in-use-p* nil
  "Keep nested encoders from overwriting the backend buffer while a batch is pending.")

(defun select-data-row-buffer ()
  (let ((backend (unless *select-data-row-buffer-in-use-p* *backend*)))
    (or (and backend (backend-select-data-row-buffer backend))
        (let ((buffer (make-array +select-data-row-buffer-size+
                                  :element-type '(unsigned-byte 8))))
          (when backend
            (setf (backend-select-data-row-buffer backend) buffer))
          buffer))))

(defun send-select-row-frame (stream row targets flush-p)
  "Send a single frame immediately, borrowing the backend buffer only
while no outer encoder owns it. Oversized fields still use streaming."
  (let ((buffer (and *backend* (not *select-data-row-buffer-in-use-p*)
                     ;; A failed attempt would render large composites twice.
                     (loop for value across row
                           never (or (sql-array-p value) (sql-record-p value)))
                     (select-data-row-buffer)))
        (*select-data-row-buffer-in-use-p* t))
    (send-select-data-row stream row targets flush-p buffer)))

;; Keep the producer and its two local frame writers in one call frame.
(declaim (inline call-with-select-row-batch))

(defun call-with-select-row-batch (stream targets flush-p function)
  "Give FUNCTION a row writer taking values and a zero-based index, and a
writer for encoded runs. Send the first row promptly. Batch the remaining complete frames
in a private or leased buffer. Drain before another message or a borrowed run."
  (declare (dynamic-extent function))
  (let ((width (length targets)) (buffer nil) (packed nil) (integer-text-p nil)
                                 (*select-data-row-buffer-in-use-p* *select-data-row-buffer-in-use-p*))
    (with-frontend-frame-batch (stream buffer used drain)
      (flet ((emit (row index)
               (when (zerop index)
                 (return-from emit (send-select-row-frame stream row targets flush-p)))
               (check-select-data-row-layout row width)
               (unless buffer
                 ;; As in printtup_prepare_info, inspect the target list once.
                 (setf integer-text-p (and (every #'zerop *select-result-formats*)
                                           (every (lambda (target)
                                                    (member (getf target :type) '(:int2 :int4 :int8)))
                                                  targets))
                       buffer (select-data-row-buffer)
                       *select-data-row-buffer-in-use-p* t))
               (let ((end (if integer-text-p
                              (encode-integer-text-data-row row buffer used)
                              (encode-small-select-data-row row targets buffer used))))
                 (when (and (null end) (plusp used))
                   (drain nil)
                   (setf end (encode-small-select-data-row row targets buffer)))
                 (if end
                     (setf used end)
                     (send-select-data-row stream row targets nil))))
             (emit-run (octets)
               (check-type octets (vector (unsigned-byte 8)))
               (setf packed t)
               (when (plusp used) (drain nil))
               (write-frontend-frame-buffer stream octets (length octets) nil)))
        (declare (dynamic-extent #'emit #'emit-run))
        (multiple-value-prog1
            (funcall function #'emit #'emit-run)
          (when (or buffer packed) (drain flush-p)))))))
