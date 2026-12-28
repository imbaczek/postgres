;;;; jsonb-gin.lisp -- The containment and existence subset of jsonb_ops.

(in-package #:pg)

(defconstant +gin-jsonb-key+ 1)
(defconstant +gin-jsonb-null+ 2)
(defconstant +gin-jsonb-bool+ 3)
(defconstant +gin-jsonb-numeric+ 4)
(defconstant +gin-jsonb-string+ 5)
(defconstant +gin-jsonb-hashed+ #x10)
(defconstant +gin-jsonb-max-length+ 125)

(defun jsonb-gin-text-token (tag text)
  "Use the jsonb.h categories and UTF-8 limit. Store the hash word directly
in a native key. Even a match on the complete text needs a heap recheck."
  (let ((size (sql-text-octet-length text)))
    (if (> size +gin-jsonb-max-length+)
        (let ((token (index-key-buffer 5 nil)))
          (setf (aref token 0) (logior tag +gin-jsonb-hashed+))
          (page-set-u32 token 1 (ldb (byte 32 0) (postgres-hash-octets (string->bytes text))))
          token)
        (let* ((end (1+ size))
               (token (index-key-buffer end nil)))
          (setf (aref token 0) tag)
          (unless (eql end (try-copy-utf8-string-to-octets text token 1 end))
            (replace token (string->bytes text) :start1 1))
          token))))

(defun jsonb-gin-scalar-token (value element-p)
  "A root scalar occupies a raw scalar array in C. Treat its string the
same way as a string array element so that ? can find either."
  (cond ((stringp value)
         (jsonb-gin-text-token (if element-p +gin-jsonb-key+ +gin-jsonb-string+) value))
        ((eq value :json-null) (jsonb-gin-text-token +gin-jsonb-null+ ""))
        ((eq value :json-true) (jsonb-gin-text-token +gin-jsonb-bool+ "t"))
        ((eq value :json-false) (jsonb-gin-text-token +gin-jsonb-bool+ "f"))
        (t (jsonb-gin-text-token +gin-jsonb-numeric+
                                 (sql-numeric-output (sql-numeric-trim-scale value))))))

(defun gin-unique-entries (sorted)
  "Unlink adjacent duplicate octet keys or packed integer TIDs in a
private sorted list. Large JSON arrays can contain many repeated keys."
  (loop with tail = sorted
        while (cdr tail)
        do (if (equalp (car tail) (cadr tail))
               (pop (cdr tail))
               (pop tail)))
  sorted)

(defun gin-sort-unique-tokens (tokens)
  (gin-unique-entries (sort tokens #'key<)))

(defun map-jsonb-gin-tokens (jsonb function)
  "Stream the raw tokens to FUNCTION. SQL NULL and empty containers
produce no tokens. A JSON null has its own token. The caller handles
duplicates, either by sorting or during accumulation."
  (unless (eq jsonb +null+)
    (let ((visited 0))
      (declare (type fixnum visited))
      (labels ((visit (value element-p)
                 ;; Empty subcontainers and repeated values may never fill
                 ;; the posting accumulator or reach a page write.
                 (when (zerop (logand (incf visited) 1023)) (check-for-interrupts))
                 (cond ((jsonb-object-value-p value)
                        (loop for (key . item) in (cdr value)
                              do (funcall function (jsonb-gin-text-token +gin-jsonb-key+ key))
                                 (visit item nil)))
                       ((jsonb-array-value-p value)
                        (loop for item across value do (visit item t)))
                       (t (funcall function (jsonb-gin-scalar-token value element-p))))))
        (visit (sql-jsonb-value jsonb) t)))))

(defun jsonb-gin-tokens (jsonb)
  "Return sorted distinct tokens for one document. Container structure is
absent from these keys, so candidates require the original predicate recheck."
  (let ((tokens nil))
    (map-jsonb-gin-tokens jsonb (lambda (token) (push token tokens)))
    (gin-sort-unique-tokens tokens)))

(defstruct (gin-query (:constructor make-gin-query (mode tokens)))
  "The supported strategies each need a single AND or OR of token leaves.
A successful probe only admits a candidate for the original SQL predicate."
  (mode :and :type (member :and :or) :read-only t)
  (tokens nil :type list :read-only t))

(defun jsonb-gin-query (operator value)
  "Return NIL for a full heap scan, including GIN_SEARCH_MODE_ALL queries.
Skip NULL array members just as the JSONB existence operators do."
  (unless (eq value +null+)
    (let ((tokens
            (cond ((string= operator "@>") (jsonb-gin-tokens value))
                  ((string= operator "?") (list (jsonb-gin-text-token +gin-jsonb-key+ value)))
                  ((member operator '("?|" "?&") :test #'string=)
                   (gin-sort-unique-tokens
                    (loop for key across (if (sql-array-p value) (sql-array-elements value) value)
                          unless (eq key +null+) collect (jsonb-gin-text-token +gin-jsonb-key+ key)))))))
      (when tokens
        (make-gin-query (if (string= operator "?|") :or :and) tokens)))))
