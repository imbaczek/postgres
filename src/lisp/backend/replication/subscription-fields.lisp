;;;; Stream SQL literals and typed Bind fields from resident or spooled data.

(in-package #:pg)

(defun logical-sql-literal (value)
  "Return NULL for NIL, or quote a string or coerced character vector.
The input must remain stable while it is counted and copied.  The result for
non-NIL input is fresh: a simple base string for base strings, or a simple
character string otherwise.  Displaced strings and fill pointers are handled
using their active length.  Apostrophes are doubled and backslashes are copied
unchanged for standard-conforming strings."
  (if (null value)
      "NULL"
      (let* ((text (if (stringp value) value (coerce (the vector value) 'string)))
             (size (+ (length text) (count #\' text) 2)))
        (if (typep text 'base-string)
            (%logical-sql-quote-base-into text (make-string size :element-type 'base-char))
            (%logical-sql-quote-into text (make-string size :element-type 'character))))))

(defun logical-utf8-size-bounded (value)
  "Count UTF-8 bytes in bounded chunks without encoding the entire string.
Invalid scalars fall back to the encoder and retain its error behavior."
  (loop for start from 0 below (length value) by 4096
        for end = (min (length value) (+ start 4096))
        sum (or (and (stringp value) (%string-span-utf8-size value start end))
                (length (string->bytes (subseq value start end))))))

(defun logical-source-value-literal (type-oid value context)
  (unless (member context '(:copy :pgoutput))
    (error "unknown logical value conversion context ~s" context))
  (when (eq value :unchanged-toast)
    (error "unchanged TOAST value cannot be used here"))
  (unless value (return-from logical-source-value-literal "NULL"))
  (let ((type (sql-type-from-oid type-oid)))
    (cond
      ((member type '(:int2 :int4 :int8))
       (unless (ignore-errors (parse-integer value :junk-allowed nil))
         (if (eq context :copy)
             (error "source returned a malformed integer value")
             (error "pgoutput integer value is malformed")))
       value)
      ((member type +logical-replication-types+) (logical-sql-literal value))
      (t (error "unsupported ~a type OID ~a"
                (if (eq context :copy) "logical copy" "pgoutput") type-oid)))))

(defclass logical-field-quote-stream (sb-gray:fundamental-character-output-stream)
  ((output :initarg :output :reader logical-field-quote-output)))

(defmethod sb-gray:stream-write-char ((stream logical-field-quote-stream) character)
  (let ((output (logical-field-quote-output stream)))
    (when (char= character #\') (write-char #\' output))
    (write-char character output))
  character)

(defclass logical-field-integer-stream (sb-gray:fundamental-character-output-stream)
  ((output :initarg :output :reader logical-field-integer-output)
   (context :initarg :context :reader logical-field-integer-context)
   (state :initform :leading :accessor logical-field-integer-state)))

(defun logical-field-integer-error (context)
  (if (eq context :copy)
      (error "source returned a malformed integer value")
      (error "pgoutput integer value is malformed")))

(defmethod sb-gray:stream-write-char ((stream logical-field-integer-stream) character)
  (let ((state (logical-field-integer-state stream))
        (space-p (find character '(#\Space #\Tab #\Newline #\Page #\Return))))
    (setf (logical-field-integer-state stream)
          (case state
            (:leading (cond (space-p :leading)
                            ((find character '(#\+ #\-)) :sign)
                            ((digit-char-p character 10) :digits)))
            (:sign (when (digit-char-p character 10) :digits))
            (:digits (cond ((digit-char-p character 10) :digits) (space-p :trailing)))
            (:trailing (when space-p :trailing))))
    (unless (logical-field-integer-state stream)
      (logical-field-integer-error (logical-field-integer-context stream)))
    (write-char character (logical-field-integer-output stream)))
  character)

(defun logical-write-integer-field (output field context)
  "Validate the full integer spelling while streaming its original characters."
  (unless (member context '(:copy :pgoutput))
    (error "unknown logical value conversion context ~s" context))
  (let ((stream (make-instance 'logical-field-integer-stream :output output :context context)))
    (logical-wire-field-visit field stream)
    (unless (member (logical-field-integer-state stream) '(:digits :trailing))
      (logical-field-integer-error context))))

(defconstant +logical-binary-bytea-min-hex-size+ 262144
  "Minimum hex size ensuring binary savings cover every Bind format code.")

(defclass logical-bytea-hex-stream (sb-gray:fundamental-character-output-stream)
  ((position :initform 0 :accessor logical-bytea-position)
   (high :initform nil :accessor logical-bytea-high)
   (buffer :initform (make-array 65536 :element-type '(unsigned-byte 8)) :reader logical-bytea-buffer)
   (used :initform 0 :accessor logical-bytea-used)
   (sink :initarg :sink :reader logical-bytea-sink)))

(defun logical-bytea-hex-flush (stream)
  (when (plusp (logical-bytea-used stream))
    (when (logical-bytea-sink stream)
      (funcall (logical-bytea-sink stream)
               (subseq (logical-bytea-buffer stream) 0 (logical-bytea-used stream))))
    (setf (logical-bytea-used stream) 0)))

(defmethod sb-gray:stream-write-char ((stream logical-bytea-hex-stream) character)
  (let ((position (logical-bytea-position stream)))
    (incf (logical-bytea-position stream))
    (cond ((= position 0) (unless (= (char-code character) 92) (throw 'noncanonical-bytea nil)))
          ((= position 1) (unless (= (char-code character) 120) (throw 'noncanonical-bytea nil)))
          (t (let* ((code (char-code character))
                    (digit (cond ((<= 48 code 57) (- code 48))
                                 ((<= 65 code 70) (+ 10 (- code 65)))
                                 ((<= 97 code 102) (+ 10 (- code 97))))))
               (unless digit (throw 'noncanonical-bytea nil))
               (if (logical-bytea-high stream)
                   (progn
                     (setf (aref (logical-bytea-buffer stream) (logical-bytea-used stream))
                           (+ (ash (logical-bytea-high stream) 4) digit)
                           (logical-bytea-high stream) nil)
                     (incf (logical-bytea-used stream))
                     (when (= (logical-bytea-used stream) (length (logical-bytea-buffer stream)))
                       (logical-bytea-hex-flush stream)))
                   (setf (logical-bytea-high stream) digit))))))
  character)

(defun logical-write-bytea-hex-binary (value sink)
  "Write canonical bytea hex as binary; NIL may follow partial SINK output."
  (catch 'noncanonical-bytea
    (let ((out (make-instance 'logical-bytea-hex-stream :sink sink)))
      (if (logical-wire-field-p value)
          (logical-wire-field-visit value out)
          (write-string value out))
      (unless (and (>= (logical-bytea-position out) 2) (null (logical-bytea-high out)))
        (throw 'noncanonical-bytea nil))
      (logical-bytea-hex-flush out)
      t)))

(defvar *logical-bind-parameters* nil)

(defvar *logical-admission-bind-state* nil)

(defun logical-bound-query (writer)
  "Render a small parameterized statement and retain scoped field writers."
  (let ((*logical-bind-parameters* (make-array 0 :adjustable t :fill-pointer 0)))
    (let ((sql (with-output-to-string (out) (funcall writer out))))
      (make-pg-client-bound-query :sql sql :parameters (coerce *logical-bind-parameters* 'list)))))

(defvar *logical-admission-binary-bytea* nil
  "Measure bytea as binary for capability-gated admission.")

(defstruct logical-admission-value bytes quotes)

(defun logical-write-value-literal (stream type value &optional (context :pgoutput))
  (cond
    ((and *logical-admission-bind-state* (logical-admission-value-p value))
     (incf (car *logical-admission-bind-state*))
     (incf (cdr *logical-admission-bind-state*) (logical-admission-value-bytes value))
     (format stream "$~d" (car *logical-admission-bind-state*)))
    ((logical-binary-bytea-p value)
     (unless (and *logical-bind-parameters* (= type 17))
       (error "binary bytea requires a bound bytea parameter"))
     (let ((index (1+ (length *logical-bind-parameters*))))
       (vector-push-extend
        (cons type (make-pg-client-binary-parameter
                    :writer (lambda (sink) (logical-binary-bytea-visit value sink))))
        *logical-bind-parameters*)
       (format stream "$~d" index)))
    ((and *logical-bind-parameters* value (not (eq value :unchanged-toast)))
     (let ((index (1+ (length *logical-bind-parameters*))))
       (vector-push-extend
        (cons type
              (if (and (= type 17)
                       (> (if (logical-wire-field-p value) (logical-wire-field-size value) (length value))
                          +logical-binary-bytea-min-hex-size+)
                       (logical-write-bytea-hex-binary value nil))
                  (make-pg-client-binary-parameter
                   :writer (lambda (sink)
                             (unless (logical-write-bytea-hex-binary value sink)
                               (error "bytea field changed while sending"))))
                  (lambda (out)
                    (if (logical-wire-field-p value)
                        (logical-wire-field-visit value out)
                        (write-string value out)))))
        *logical-bind-parameters*)
       (format stream "$~d" index)))
    ((logical-admission-value-p value)
     (unless (and (typep stream 'pg-client-query-output-stream)
                  (null (utf8-output-buffer stream)))
       (error "logical admission values require a counting stream"))
     (flush-utf8-output stream)
     (incf (utf8-output-size stream)
           (+ (logical-admission-value-bytes value)
              (if (member type '(20 21 23)) 0
                  (+ 2 (logical-admission-value-quotes value))))))
    ((and (member type '(20 21 23)) (logical-wire-field-p value))
     (logical-write-integer-field stream value context))
    ((or (null value) (eq value :unchanged-toast) (member type '(20 21 23)))
     (write-string (logical-source-value-literal type value context) stream))
    ((member type '(17 25 114 199 1001 3802 3807 700 701 1043 1082 1083 1114 1184 1186 1266 1700))
     (write-char #\' stream)
     (if (logical-wire-field-p value)
         (logical-wire-field-visit value
                                   (make-instance 'logical-field-quote-stream :output stream))
         (loop for character across value do
           (when (char= character #\') (write-char #\' stream))
           (write-char character stream)))
     (write-char #\' stream))
    (t (logical-source-value-literal type value context))))
