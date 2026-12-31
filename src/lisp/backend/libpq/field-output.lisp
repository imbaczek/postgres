;;;; Text field writers and bounded byte delivery.

(in-package #:pg)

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
