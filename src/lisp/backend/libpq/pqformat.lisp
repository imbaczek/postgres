;;;; pqformat.lisp -- backend message constructors.

(in-package #:pg)

(defvar *logical-ddl-responses-deferred-p* nil)

(defvar *logical-ddl-deferred-responses* nil)

(defmacro with-backend-message ((stream message-type payload) &body body)
  "Build PAYLOAD, append BODY to it, then write MESSAGE-TYPE to STREAM."
  `(let ((,payload (make-payload)))
     ,@body
     (write-message ,stream ,message-type ,payload)))

(defun send-auth-ok (stream)
  (with-backend-message (stream #\R p)
    (payload-push-u32 p 0)))             ; AuthenticationOk

(defun send-parameter-status (stream name value)
  (with-backend-message (stream #\S p)
    (payload-push-cstring p name)
    (payload-push-cstring p value)))

(defun send-backend-key-data (stream pid secret)
  (with-backend-message (stream #\K p)
    (payload-push-u32 p pid)
    (payload-push-u32 p secret)))

(declaim (special *physical-slot-cold-cleanup-owner*))

(defun send-ready-for-query (stream status)
  "Report changed session parameters before sending the ready status."
  (if *physical-slot-cold-cleanup-owner*
      (finish-output stream)
      (progn
        (session-report-parameters stream)
        (let ((payload (make-array 1 :element-type '(unsigned-byte 8)
                                     :initial-element (char-code status))))
          (declare (dynamic-extent payload))
          (write-message stream #\Z payload)))))

(defun send-empty-query-response (stream)
  (write-message stream #\I (make-payload)))

(defvar *defer-command-complete-p* nil)

(defvar *deferred-command-completes* nil)

(defun wire-integer-size (value)
  "Count bytes for a base-ten integer including its optional minus sign.
Use numutils.c's decimalLength64 estimate from the bit count, then
correct the possible one-digit overestimate at the power of ten.
The zero threshold counts a digit even for an empty bit string."
  (declare (type (integer -9223372036854775808 18446744073709551615) value)
           (optimize (speed 3)))
  (let* ((magnitude (abs value))
         (power (ash (* 1233 (integer-length magnitude)) -12))
         (thresholds (load-time-value
                      (make-array 20 :element-type '(unsigned-byte 64)
                                     :initial-contents (cons 0 (loop for i from 1 to 19 collect (expt 10 i)))) t)))
    (declare (type (simple-array (unsigned-byte 64) (20)) thresholds))
    (+ (if (minusp value) 1 0) power
       (if (>= magnitude (aref thresholds power)) 1 0))))

(defun store-wire-integer (value buffer end)
  "Write backwards from END using pairs of digits, as in pg_ulltoa_n.
WIRE-INTEGER-SIZE reserves the exact space, including any minus sign."
  (declare (type (integer -9223372036854775808 18446744073709551615) value)
           (type (simple-array (unsigned-byte 8) (*)) buffer)
           (type fixnum end)
           (optimize (speed 3)))
  (let ((magnitude (abs value))
        (pairs (load-time-value
                (let ((digits (make-array 200 :element-type '(unsigned-byte 8))))
                  (dotimes (i 100 digits)
                    (multiple-value-bind (tens ones) (truncate i 10)
                      (setf (aref digits (* 2 i)) (+ (char-code #\0) tens)
                            (aref digits (1+ (* 2 i))) (+ (char-code #\0) ones))))) t)))
    (declare (type (unsigned-byte 64) magnitude)
             (type (simple-array (unsigned-byte 8) (200)) pairs))
    (loop while (>= magnitude 100)
          do (multiple-value-bind (quotient pair) (truncate magnitude 100)
               (setf (aref buffer (decf end)) (aref pairs (1+ (* 2 pair)))
                     (aref buffer (decf end)) (aref pairs (* 2 pair))
                     magnitude quotient)))
    (setf (aref buffer (decf end)) (aref pairs (1+ (* 2 magnitude))))
    (when (>= magnitude 10)
      (setf (aref buffer (decf end)) (aref pairs (* 2 magnitude))))
    (when (minusp value)
      (setf (aref buffer (1- end)) (char-code #\-))))
  (values))

(defun counted-command-payload (tag count)
  "Encode an ASCII command name and row count with the protocol's trailing NUL."
  (declare (type (unsigned-byte 64) count))
  (let* ((space (length tag))
         (end (+ space 1 (wire-integer-size count)))
         (payload (make-array (1+ end) :element-type '(unsigned-byte 8))))
    (unless (try-copy-ascii-string-to-octets tag payload 0 space)
      (error "Non-ASCII command tag ~s" tag))
    (setf (aref payload space) (char-code #\Space)
          (aref payload end) 0)
    (store-wire-integer count payload end)
    payload))

(defun send-command-complete (stream tag &optional count)
  "With an unsigned 64-bit COUNT, encode the ASCII TAG and count directly.
Deferred responses retain the complete tag as a string."
  (flet ((complete-tag () (if count (format nil "~a ~d" tag count) tag)))
    (cond (*defer-command-complete-p*
           (push (list stream (complete-tag)) *deferred-command-completes*)
           nil)
          (*logical-ddl-responses-deferred-p*
           (push (list :command-complete stream (complete-tag)) *logical-ddl-deferred-responses*))
          (t (write-message stream #\C
                            (if count
                                (counted-command-payload tag count)
                                (sb-ext:string-to-octets tag :external-format :utf-8 :null-terminate t)))))))

(defun send-diagnostic-response (stream kind severity sqlstate message detail position hint)
  "Serialize the fields shared by ErrorResponse and NoticeResponse."
  (with-backend-message (stream kind p)
    (flet ((field (code value)
             (payload-push-byte p (char-code code))
             (payload-push-cstring p value)))
      (field #\S severity)
      (field #\V severity)
      (field #\C sqlstate)
      (field #\M message)
      (when detail (field #\D detail))
      (when position (field #\P (princ-to-string position)))
      (when hint (field #\H hint)))
    (vector-push-extend 0 p)))

(defun send-error-response (stream condition)
  (if (typep condition 'pg-error)
      (send-diagnostic-response stream #\E (pg-error-severity condition)
                                (pg-error-sqlstate condition) (pg-error-message condition)
                                (pg-error-detail condition) (pg-error-position condition)
                                (pg-error-hint condition))
      (send-diagnostic-response stream #\E "ERROR" "XX000" (princ-to-string condition) nil nil nil)))

(defun send-notice (stream message &optional (severity "NOTICE")
                                     (sqlstate (if (string= severity "NOTICE") "00000" "01000"))
                                     detail hint)
  (if *logical-ddl-responses-deferred-p*
      (push (list :notice stream message severity sqlstate detail hint)
            *logical-ddl-deferred-responses*)
      (send-diagnostic-response stream #\N severity sqlstate message detail nil hint)))

(defun flush-logical-ddl-deferred-responses (responses)
  (dolist (response responses)
    (ecase (first response)
      (:command-complete
       (apply #'send-command-complete (rest response)))
      (:notice
       (apply #'send-notice (rest response)))))
  (values))

(defun call-with-logical-ddl-response-collection (function)
  "Collect DDL notices and command tags for the caller to flush after commit.
The dynamic queue is private to this call. If FUNCTION fails, it is discarded."
  (let ((*logical-ddl-responses-deferred-p* t)
        (*logical-ddl-deferred-responses* nil))
    (let ((result (funcall function)))
      (values result (nreverse *logical-ddl-deferred-responses*)))))

(defun warning-notice (control-string &rest args)
  "Send a WARNING to the current frontend connection, if there is one.

PostgreSQL reports an unknown PID from PG_CANCEL_BACKEND() /
PG_TERMINATE_BACKEND() with ereport(WARNING) and returns false; this is the
closest equivalent."
  (when *output-stream*
    (send-notice *output-stream*
                 (apply #'format nil control-string args)
                 "WARNING")))

;;; A result column description for RowDescription.
(defstruct result-column
  name
  (table-oid 0)
  (attnum 0)
  (type-oid +textoid+)
  (typlen -1)
  (typmod -1)
  (format 0))

(defun send-row-description (stream columns)
  (with-backend-message (stream #\T p)
    (payload-push-u16 p (length columns))
    (dolist (col columns)
      (payload-push-cstring p (result-column-name col))
      (payload-push-u32 p (result-column-table-oid col))
      (payload-push-u16 p (result-column-attnum col))
      (payload-push-u32 p (result-column-type-oid col))
      (payload-push-u16 p (logand (result-column-typlen col) #xFFFF))
      (payload-push-u32 p (logand (result-column-typmod col) #xFFFFFFFF))
      (payload-push-u16 p (result-column-format col)))))

(defun send-data-row-text (stream values)
  "VALUES is a list of either strings (already text) or NIL for NULL."
  (with-backend-message (stream #\D p)
    (payload-push-u16 p (length values))
    (dolist (v values)
      (if (null v)
          (payload-push-u32 p #xFFFFFFFF)   ; -1 length
          (let ((bytes (if (stringp v) (string->bytes v) v)))
            (payload-push-u32 p (length bytes))
            (payload-push p bytes))))))
