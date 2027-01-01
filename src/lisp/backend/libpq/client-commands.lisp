;;;; Send simple and extended queries with bounded parameter writers.

(in-package #:pg)

(defstruct pg-client-query-plan writer)

(defstruct (pg-client-bound-query
            (:constructor make-pg-client-bound-query)
            (:constructor make-pg-client-select-query (sql result-formats &aux (describe-p t))))
  "Keep Parse and Bind metadata together. A copy SELECT requests a portal
description even if the table has no rows."
  sql parameters result-formats describe-p)

(defstruct pg-client-binary-parameter writer)

(defclass pg-client-query-output-stream (utf8-output-stream) ()
  ;; Bind fields are usually short. Long strings go straight to the sink.
  (:default-initargs :characters (make-array 128 :element-type 'character :fill-pointer 0)))

(defmethod sb-gray:stream-write-char :before ((stream pg-client-query-output-stream) character)
  (declare (ignore stream))
  (when (char= character (code-char 0)) (error "SQL query contains a null byte")))

(defmethod sb-gray:stream-write-string ((stream pg-client-query-output-stream) string
                                        &optional (start 0) end)
  (if (eq (class-of stream) (load-time-value (find-class 'pg-client-query-output-stream)))
      (write-utf8-blocks stream string start end :reject-nul-p t :direct-limit 4096)
      (call-next-method)))

(defun pg-client-bound-field-write (writer sink &optional (limit +max-query-message-size+))
  "Use the query stream's NUL check for both passes over a bound parameter."
  (write-checked-utf8 writer sink limit 'pg-client-query-output-stream))

(defun pg-client-bound-parameter-write (parameter sink &optional (limit +max-query-message-size+))
  (if (pg-client-binary-parameter-p parameter)
      (with-checked-output (emit sink limit)
        (funcall (pg-client-binary-parameter-writer parameter) #'emit))
      (pg-client-bound-field-write parameter sink limit)))

(defun pg-client-parse-size (sql parameter-count)
  "Include the length, unnamed statement, query terminator, count and OIDs."
  (when (find (code-char 0) sql) (error "SQL query contains a null byte"))
  (+ 8 (* 4 parameter-count) (sql-text-octet-length sql)))

(defun pg-client-bind-overhead (count binary-p &optional (result-count 0))
  "Include the length, two empty names, three counts, formats and field lengths."
  (+ 12 (* count (if binary-p 6 4)) (* result-count 2)))

(defun pg-client-parse-payload (sql params count)
  "Snapshot Parse bytes, field writers and formats before any writer runs."
  (let ((size (pg-client-parse-size sql count)))
    (when (> size +max-query-message-size+) (error "Parse frame exceeds size limit"))
    (let* ((bytes (string->bytes sql))
           (position (+ 2 (length bytes)))
           (writers (make-array count))
           (binary-p nil)
           (payload (make-array (- size 4) :element-type '(unsigned-byte 8) :initial-element 0)))
      (unless (and (= (+ position 6 (* 4 count)) size) (not (find 0 bytes)))
        (error "SQL query changed before Parse"))
      (replace payload bytes :start1 1)
      (store-wire-u16 payload position count)
      (loop for param in params for i from 0
            for index from (+ position 2) by 4
            do (unless (and (consp param) (typep (car param) '(unsigned-byte 32)))
                 (error "invalid bind parameter descriptor"))
               (store-wire-u32 payload index (car param))
               (let ((writer (cdr param)))
                 (setf (aref writers i)
                       (cond ((functionp writer) writer)
                             ((and (= (car param) 17)
                                   (pg-client-binary-parameter-p writer)
                                   (functionp (pg-client-binary-parameter-writer writer)))
                              (setf binary-p t)
                              (copy-pg-client-binary-parameter writer))
                             (t (error "invalid bind parameter descriptor"))))))
      (values payload writers binary-p))))

(defun pg-client-write-bind (stream writers formats binary-p size checks)
  "Emit the measured fields, checking both the length and CRC on the wire."
  (declare (type simple-vector writers) (type (simple-array (unsigned-byte 32) (*)) checks))
  (let ((word (make-array 4 :element-type '(unsigned-byte 8)))
        (count (length writers)))
    (declare (dynamic-extent word))
    (flet ((put16 (n)
             (store-wire-u16 word 0 n)
             (write-sequence word stream :end 2))
           (put32 (n)
             (store-wire-u32 word 0 n)
             (write-sequence word stream)))
      (write-byte (char-code #\B) stream)
      (put32 size)
      (put16 0) ; unnamed portal and statement
      (put16 (if binary-p count 0))
      (when binary-p
        (loop for writer across writers
              do (put16 (if (pg-client-binary-parameter-p writer) 1 0))))
      (put16 count)
      (loop with sink = (lambda (bytes) (write-sequence bytes stream))
            for writer across writers for i from 0 by 2
            for expected = (aref checks i)
            do (put32 expected)
               (multiple-value-bind (actual checksum)
                   (pg-client-bound-parameter-write writer sink expected)
                 (unless (and (= actual expected) (= checksum (aref checks (1+ i))))
                   (error "Bind parameter changed while sending"))))
      (put16 (length formats))
      (dolist (format formats) (put16 format)))))

(defun pg-client-send-bound-query (client query)
  "Preflight every parameter before Parse, Bind, optional Describe, Execute and Sync.
A dedicated connection may rebind its last unnamed, parameterless SELECT with
no intervening commands. Sync drops the portal but preserves the statement."
  (let* ((sql (pg-client-bound-query-sql query))
         (params (pg-client-bound-query-parameters query))
         (count (length params))
         (result-formats (pg-client-bound-query-result-formats query))
         (describe-p (pg-client-bound-query-describe-p query)))
    (unless (<= count #xffff) (error "too many bind parameters"))
    (unless (and (<= (length result-formats) #xffff)
                 (every (lambda (format) (member format '(0 1))) result-formats))
      (error "invalid result formats"))
    (multiple-value-bind (parse writers binary-p)
        (if (eq sql :rebind-unnamed-select)
            (progn
              (unless (and describe-p (zerop count)) (error "invalid SELECT rebind"))
              (values nil #() nil))
            (pg-client-parse-payload sql params count))
      (let* ((formats (copy-list result-formats))
             (bind-length (pg-client-bind-overhead count binary-p (length formats)))
             (checks (make-array (* 2 count) :element-type '(unsigned-byte 32))))
        (loop for writer across writers for i from 0 by 2
              do (multiple-value-bind (size checksum) (pg-client-bound-parameter-write writer nil)
                   (incf bind-length size)
                   (setf (aref checks i) size (aref checks (1+ i)) checksum)))
        (when (> bind-length +max-query-message-size+) (error "Bind frame exceeds size limit"))
        (with-pg-client-io (stream client)
          (when parse (write-message stream #\P parse :flush nil))
          (pg-client-write-bind stream writers formats binary-p bind-length checks)
          (when describe-p
            (write-message stream #\D #(80 0) :flush nil))
          (write-message stream #\E #(0 0 0 0 0) :flush nil)
          (write-message stream #\S #()))))))

(defun pg-client-query-plan-size (plan)
  "Validate the complete producer and return its UTF-8 byte length."
  (let ((size (with-utf8-output (out nil :class 'pg-client-query-output-stream)
                (funcall (pg-client-query-plan-writer plan) out))))
    (when (> (+ size 5) +max-query-message-size+)
      (error "SQL query exceeds PostgreSQL message length"))
    size))

(defun pg-client-write-query (client size source)
  "Send a preflighted Query. Reject overruns before writing a changed block."
  (with-pg-client-io (stream client)
    (let ((header (make-array 5 :element-type '(unsigned-byte 8))) (written 0))
      (declare (dynamic-extent header))
      (setf (aref header 0) (char-code #\Q))
      (store-wire-u32 header 1 (+ size 5))
      (write-sequence header stream)
      (flet ((emit (bytes)
               (incf written (length bytes))
               (when (> written size) (error "SQL query changed while sending"))
               (write-sequence bytes stream)))
        (if (stringp source)
            (loop for start from 0 below (length source) by 4096
                  for end = (min (length source) (+ start 4096))
                  for bytes = (sb-ext:string-to-octets source :start start :end end :external-format :utf-8)
                  do (when (find 0 bytes) (error "SQL query contains a null byte"))
                     (emit bytes))
            (with-utf8-output (out #'emit :class 'pg-client-query-output-stream)
              (funcall (pg-client-query-plan-writer source) out))))
      (unless (= written size) (error "SQL query changed while sending"))
      (write-byte 0 stream)
      (force-output stream))))

(defun pg-client-send-query-plan (client plan)
  "Preflight and emit a deterministic query producer without a full SQL string."
  (pg-client-write-query client (pg-client-query-plan-size plan) plan))

(defun pg-client-send-query (client query)
  (when (find (code-char 0) query) (error "SQL query contains a null byte"))
  (let ((size (sql-text-octet-length query)))
    (when (> (+ size 5) #x7fffffff)
      (error "SQL query exceeds PostgreSQL message length"))
    (pg-client-write-query client size query)))
