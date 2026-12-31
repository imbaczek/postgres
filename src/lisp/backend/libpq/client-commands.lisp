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

(defclass pg-client-query-output-stream (utf8-output-stream) ())

(defmethod sb-gray:stream-write-char :before ((stream pg-client-query-output-stream) character)
  (declare (ignore stream))
  (when (char= character (code-char 0)) (error "SQL query contains a null byte")))

(defun pg-client-bound-field-write (writer sink &optional (limit +max-query-message-size+))
  "Use the query stream's NUL check for both passes over a bound parameter."
  (write-checked-utf8 writer sink limit 'pg-client-query-output-stream))

(defun pg-client-bound-parameter-write (parameter sink &optional (limit +max-query-message-size+))
  (if (pg-client-binary-parameter-p parameter)
      (with-checked-output (emit sink limit)
        (funcall (pg-client-binary-parameter-writer parameter) #'emit))
      (pg-client-bound-field-write parameter sink limit)))

(defun pg-client-send-bound-query (client query)
  "Send Parse/Bind/Execute/Sync, preflighting every parameter before Parse."
  (let* ((sql (pg-client-bound-query-sql query))
         (params (pg-client-bound-query-parameters query))
         (stream (pg-client-stream client))
         (result-formats (pg-client-bound-query-result-formats query))
         (lengths nil) (checksums nil)
         (binary-p (some (lambda (param) (pg-client-binary-parameter-p (cdr param))) params))
         (bind-length (+ 12 (* 4 (length params)) (if binary-p (* 2 (length params)) 0)
                         (* 2 (length result-formats))))
         (started nil) (complete nil))
    (unless (<= (length params) #xffff) (error "too many bind parameters"))
    (unless (and (<= (length result-formats) #xffff)
                 (every (lambda (format) (member format '(0 1))) result-formats))
      (error "invalid result formats"))
    (when (find (code-char 0) sql) (error "SQL query contains a null byte"))
    (let ((sql-size (loop for start from 0 below (length sql) by 4096
                          sum (length (string->bytes (subseq sql start (min (length sql) (+ start 4096))))))))
      (when (> (+ 8 (* 4 (length params)) sql-size) +max-query-message-size+)
        (error "Parse frame exceeds size limit")))
    (unless (every (lambda (param)
                     (and (consp param) (typep (car param) '(unsigned-byte 32))
                          (or (functionp (cdr param))
                              (and (= (car param) 17)
                                   (pg-client-binary-parameter-p (cdr param))
                                   (functionp (pg-client-binary-parameter-writer (cdr param)))))))
                   params)
      (error "invalid bind parameter descriptor"))
    (dolist (param params)
      (multiple-value-bind (size checksum) (pg-client-bound-parameter-write (cdr param) nil)
        (incf bind-length size)
        (push size lengths) (push checksum checksums)))
    (when (> bind-length +max-query-message-size+) (error "Bind frame exceeds size limit"))
    (let ((parse (make-payload)) (execute (make-payload)))
      (payload-push-byte parse 0)
      (payload-push-cstring parse sql)
      (payload-push-u16 parse (length params))
      (dolist (param params) (payload-push-u32 parse (car param)))
      (when (> (+ 4 (length parse)) +max-query-message-size+)
        (error "Parse frame exceeds size limit"))
      (payload-push-byte execute 0) (payload-push-u32 execute 0)
      (unwind-protect
           (progn
             (setf started t)
             (write-message stream #\P parse)
             (write-byte (char-code #\B) stream)
             (write-sequence (u32-to-bytes bind-length) stream)
             (write-byte 0 stream) (write-byte 0 stream)
             (write-sequence (u16-to-bytes (if binary-p (length params) 0)) stream)
             (when binary-p
               (dolist (param params)
                 (write-sequence (u16-to-bytes (if (pg-client-binary-parameter-p (cdr param)) 1 0)) stream)))
             (write-sequence (u16-to-bytes (length params)) stream)
             (loop for param in params for size in (nreverse lengths)
                   for expected in (nreverse checksums)
                   do (write-sequence (u32-to-bytes size) stream)
                      (multiple-value-bind (actual checksum)
                          (pg-client-bound-parameter-write
                           (cdr param)
                           (lambda (bytes) (write-sequence bytes stream)) size)
                        (unless (and (= actual size) (= checksum expected))
                          (error "Bind parameter changed while sending"))))
             (write-sequence (u16-to-bytes (length result-formats)) stream)
             (dolist (format result-formats) (write-sequence (u16-to-bytes format) stream))
             (when (pg-client-bound-query-describe-p query)
               (write-message stream #\D #(80 0)))
             (write-message stream #\E execute)
             (write-message stream #\S #())
             (setf complete t))
        (when (and started (not complete)) (pg-client-close client))))))

(defun pg-client-query-plan-size (plan)
  "Validate the complete producer and return its UTF-8 byte length."
  (let ((size (with-utf8-output (out nil :class 'pg-client-query-output-stream)
                (funcall (pg-client-query-plan-writer plan) out))))
    (when (> (+ size 5) +max-query-message-size+)
      (error "SQL query exceeds PostgreSQL message length"))
    size))

(defun pg-client-send-query-plan (client plan)
  "Preflight and emit a deterministic query producer without a full SQL string."
  (let* ((writer (pg-client-query-plan-writer plan)))
    (let* ((size (pg-client-query-plan-size plan))
           (length (+ size 5)) (stream (pg-client-stream client))
           (started nil) (complete nil) (written 0))
      (unwind-protect
           (progn
             (setf started t)
             (write-byte (char-code #\Q) stream)
             (write-sequence (u32-to-bytes length) stream)
             (flet ((emit (bytes)
                      (incf written (length bytes))
                      (when (> written size)
                        (error "SQL query changed while sending"))
                      (write-sequence bytes stream)))
               (with-utf8-output (output #'emit :class 'pg-client-query-output-stream)
                 (funcall writer output)))
             (unless (= written size) (error "SQL query changed while sending"))
             (write-byte 0 stream)
             (force-output stream)
             (setf complete t))
        (when (and started (not complete)) (pg-client-close client))))))

(defun pg-client-send-query (client query)
  (when (find (code-char 0) query)
    (error "SQL query contains a null byte"))
  (let* ((size (loop for start from 0 below (length query) by 4096
                     sum (length (string->bytes
                                  (subseq query start (min (length query) (+ start 4096)))))))
         (frame-length (+ size 5))
         (stream (pg-client-stream client))
         (started nil)
         (complete nil))
    (unless (<= frame-length #x7fffffff)
      (error "SQL query exceeds PostgreSQL message length"))
    (unwind-protect
         (progn
           (setf started t)
           (write-byte (char-code #\Q) stream)
           (write-sequence (u32-to-bytes frame-length) stream)
           (loop for start from 0 below (length query) by 4096
                 for bytes = (string->bytes
                              (subseq query start (min (length query) (+ start 4096))))
                 sum (length bytes) into written
                 do (write-sequence bytes stream)
                 finally (unless (= written size)
                           (error "SQL query changed while sending")))
           (write-byte 0 stream)
           (force-output stream)
           (setf complete t))
      (when (and started (not complete))
        (pg-client-close client)))))
