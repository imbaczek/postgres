;;;; exec_result.lisp -- Result column metadata and PostgreSQL DataRow encoding.

(in-package #:pg)

(defun target->result-column (target)
  (let ((oid (type-oid (getf target :type))))
    (make-result-column :name (getf target :name)
                        :table-oid (getf target :table-oid)
                        :attnum (sql-result-column-attnum
                                 (getf target :table-oid) (getf target :attnum))
                        :type-oid oid
                        :typlen (sql-expression-type-length (getf target :type))
                        :typmod (getf target :typmod)
                        :format 0)))

(defun select-write-bytea-text (out bytes format)
  "Write PostgreSQL bytea text without building a value-sized string."
  (check-type bytes (vector (unsigned-byte 8)))
  (if (string= format "escape")
      (loop for byte across bytes
            do (cond ((= byte 92) (write-char #\\ out) (write-char #\\ out))
                     ((or (< byte 32) (> byte 126))
                      (write-char #\\ out)
                      (write-char (digit-char (ldb (byte 2 6) byte)) out)
                      (write-char (digit-char (ldb (byte 3 3) byte)) out)
                      (write-char (digit-char (ldb (byte 3 0) byte)) out))
                     (t (write-char (code-char byte) out))))
      (let ((digits "0123456789abcdef"))
        (write-char #\\ out) (write-char #\x out)
        (loop for byte across bytes
              do (write-char (char digits (ash byte -4)) out)
                 (write-char (char digits (logand byte 15)) out)))))

(defun select-row-field-writer (value type)
  "Return text, raw text octets, a repeatable writer, or NIL for SQL NULL."
  (cond ((eq value +null+) nil)
        ((and (eq type :text) (typep value '(vector (unsigned-byte 8)))) value)
        ((eq type :bytea)
         (let ((format (or (session-extra-setting-value "bytea_output") "hex")))
           (lambda (out) (select-write-bytea-text out value format))))
        ((eq type :jsonb) (lambda (out) (sql-jsonb-write value out)))
        (t (let ((text (value->text value type)))
             (unless (stringp text) (error "invalid DataRow field"))
             text))))

(defun select-row-utf8-write (writer sink &optional (limit #x7fffffff))
  (multiple-value-bind (counter metrics) (logical-encoding-sink limit)
    (let ((out (make-instance 'logical-utf8-output-stream
                              :buffer (lambda (octets)
                                        (funcall counter octets)
                                        (when sink (funcall sink octets))))))
      (funcall writer out)
      (logical-flush-utf8-output out)
      (multiple-value-bind (count checksum) (funcall metrics)
        (unless (= count (logical-utf8-size out)) (error "invalid DataRow field count"))
        (values count checksum)))))

(defvar *select-result-formats* nil
  "Optional per-column PostgreSQL result format codes for SELECT rows.")

(defvar *select-suppress-description* nil)

(defvar *select-expected-result-columns* nil)

(defun select-row-binary-bytea-write (value sink &optional (limit #x7fffffff))
  "Count, checksum and optionally emit a bytea value in bounded blocks."
  (check-type value (vector (unsigned-byte 8)))
  (multiple-value-bind (counting metrics) (logical-encoding-sink limit)
    (loop for start from 0 below (length value) by 65536
          for part = (subseq value start (min (length value) (+ start 65536)))
          do (funcall counting part) (when sink (funcall sink part)))
    (funcall metrics)))

(defun select-row-text-write (writer sink &optional (limit #x7fffffff))
  (cond ((stringp writer)
         (select-row-utf8-write (lambda (out) (write-string writer out)) sink limit))
        ((typep writer '(vector (unsigned-byte 8)))
         (select-row-binary-bytea-write writer sink limit))
        (t (select-row-utf8-write writer sink limit))))

(defun select-row-binary-write (value type sink &optional (limit #x7fffffff))
  "Count, checksum and optionally emit a supported binary field."
  (multiple-value-bind (counting metrics) (logical-encoding-sink limit)
    (flet ((emit (octets) (funcall counting octets) (when sink (funcall sink octets))))
      (case type
        (:bool (emit (if value #(1) #(0))))
        (:uuid (emit (sql-uuid-bytes value)))
        (:bytea (select-row-binary-bytea-write value #'emit limit))
        (:numeric (emit (extended-binary-numeric-output value)))
        ((:text :varchar :json :jsonb)
         (when (eq type :jsonb) (emit (vector 1)))
         (select-row-text-write (select-row-field-writer value type) #'emit limit))
        (otherwise (error "unsupported binary DataRow type"))))
    (funcall metrics)))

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

(defconstant +select-data-row-buffer-size+ 4096)

(declaim (inline store-select-data-row-u32))
(defun store-select-data-row-u32 (buffer position value)
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type fixnum position)
           (type (unsigned-byte 32) value))
  (setf (aref buffer position) (ldb (byte 8 24) value)
        (aref buffer (+ position 1)) (ldb (byte 8 16) value)
        (aref buffer (+ position 2)) (ldb (byte 8 8) value)
        (aref buffer (+ position 3)) (ldb (byte 8 0) value)))

(defun encode-small-select-data-row (values targets buffer)
  "Build a complete text DataRow in BUFFER and return its exclusive end.
Return NIL when a field or the frame cannot fit, leaving BUFFER as scratch.
The caller owns BUFFER and can reuse it after the frame is written."
  (declare (type (simple-array (unsigned-byte 8) (*)) buffer))
  (let ((position 7)
        (width (length targets))
        (limit (length buffer)))
    (declare (type fixnum position))
    (loop for value across values for target in targets
          for writer = (select-row-field-writer value (getf target :type))
          for octets = (cond ((null writer) nil)
                             ((and (stringp writer) (<= (length writer) 1024))
                              (string->bytes writer))
                             (t (return-from encode-small-select-data-row nil)))
          do (let* ((size (length octets))
                    (end (+ position 4 size)))
               (when (> end limit) (return-from encode-small-select-data-row nil))
               (store-select-data-row-u32 buffer position (if octets size #xffffffff))
               (when octets (replace buffer octets :start1 (+ position 4)))
               (setf position end)))
    (setf (aref buffer 0) (char-code #\D)
          (aref buffer 5) (ldb (byte 8 8) width)
          (aref buffer 6) (ldb (byte 8 0) width))
    (store-select-data-row-u32 buffer 1 (1- position))
    position))

(defun write-small-select-data-row (stream buffer end flush-p)
  "Write BUFFER through END, closing the connection if transmission fails.
FLUSH-P controls whether the completed frame is flushed immediately."
  (let ((complete nil))
    (sb-sys:without-interrupts
      (unwind-protect
           (sb-sys:with-local-interrupts
             (with-backend-client-write-wait (stream)
               (write-sequence buffer stream :end end)
               (when flush-p (force-output stream)))
             (setf complete t))
        (unless complete (ignore-errors (close stream :abort t)))))))

(defun send-select-data-row (stream values targets &optional (flush-p t) frame-buffer)
  "Preflight every field, then write a DataRow.
FRAME-BUFFER, when supplied, is reusable scratch for small text frames.
Small encoded frames may stay in the stream buffer when FLUSH-P is false.
Large fields are emitted in chunks and checked against their preflight values.
Close the stream on a failed write, since a partial frame cannot be retried."
  (unless (and (= (length values) (length targets)) (<= (length targets) #xffff))
    (error "invalid DataRow width"))
  (when (and frame-buffer (null *select-result-formats*))
    (let ((end (encode-small-select-data-row values targets frame-buffer)))
      (when end
        (write-small-select-data-row stream frame-buffer end flush-p)
        (return-from send-select-data-row (values)))))
  (let ((fields nil) (size (+ 6 (* 4 (length targets)))) (cached-bytes 0)
                     (all-encoded-p t))
    (when (and *select-result-formats* (/= (length *select-result-formats*) (length targets)))
      (error "DataRow result format count mismatch"))
    (loop for value across values for target in targets for index from 0
          for format = (if *select-result-formats* (aref *select-result-formats* index) 0)
          for binary = (= format 1)
          for type = (getf target :type)
          for writer = (if (and binary (not (eq value +null+))) (cons value type)
                           (select-row-field-writer value type))
          ;; Materialize small, already-rendered fields once. Large fields still
          ;; stream in bounded chunks and validate the second pass.
          for encoded = (and (stringp writer) (<= (length writer) 1024)
                             (<= (+ cached-bytes (* 4 (length writer))) 65536)
                             (string->bytes writer))
          do (cond (encoded (incf cached-bytes (length encoded)))
                   (writer (setf all-encoded-p nil)))
             (unless (or (= format 0) (and binary (extended-binary-type-p type)))
               (error "unsupported DataRow result format"))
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
                   (with-backend-client-write-wait (stream)
                     (when last-byte (write-byte last-byte stream))
                     (when (> (length octets) 1)
                       (write-sequence octets stream :end (1- (length octets)))))
                   (setf last-byte (aref octets (1- (length octets)))))))
        (sb-sys:without-interrupts
          (unwind-protect
               (sb-sys:with-local-interrupts
                 (if frame
                     (with-backend-client-write-wait (stream)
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
                       (with-backend-client-write-wait (stream)
                         (write-byte last-byte stream))))
                 (when (or flush-p (null frame))
                   (with-backend-client-write-wait (stream) (force-output stream)))
                 (setf complete t))
            (unless complete (ignore-errors (close stream :abort t))))))))
  (values))

(defun send-select-row (stream row targets &optional (flush-p t) frame-buffer)
  (send-select-data-row stream (car row) targets flush-p frame-buffer))
