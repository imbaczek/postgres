;;;; Check relation tuples and emit subscriber statements.

(in-package #:pg)

(defun logical-validate-pgoutput-tuple (relation tuple unchanged-allowed-p)
  "Check tuple width and pgoutput's external marker against column types."
  (unless (= (length tuple) (length (pgoutput-relation-columns relation)))
    (error "pgoutput tuple width does not match relation metadata"))
  (loop for value across tuple for column in (pgoutput-relation-columns relation)
        when (eq value :unchanged-toast)
          do (let ((type (sql-type-from-oid (pgoutput-column-type-oid column))))
               (unless (and unchanged-allowed-p (member type +logical-replication-types+)
                            (heap-varlena-type-p type))
                 (error "invalid pgoutput unchanged TOAST marker"))))
  (loop for value across tuple for column in (pgoutput-relation-columns relation)
        when (and (logical-binary-bytea-p value) (/= (pgoutput-column-type-oid column) 17))
          do (error "unsupported pgoutput binary column type"))
  tuple)

(defun logical-write-insert-fields (stream table columns row context)
  "Emit the INSERT shared by initial copy, row application and admission.
The caller has checked that the row covers the complete column list."
  (declare (type list columns) (type vector row))
  (write-string "INSERT INTO " stream)
  (write-string table stream)
  (write-string " (" stream)
  (loop for column in columns for first = t then nil do
    (unless first (write-string ", " stream))
    (write-string (logical-column-name column) stream))
  (write-string ") VALUES (" stream)
  (loop for column in columns for value across row for first = t then nil do
    (unless first (write-string ", " stream))
    (logical-write-value-literal stream (logical-column-type-oid column) value context))
  (write-char #\) stream))

(defun logical-write-insert (stream relation tuple)
  (logical-validate-pgoutput-tuple relation tuple nil)
  (logical-write-insert-fields stream (pgoutput-relation-name relation)
                               (pgoutput-relation-columns relation) tuple :pgoutput))

(defun logical-write-key-predicate (stream relation tuple)
  "Walk the full K or N tuple in relation order, emitting only identity columns.
NULLS NOT DISTINCT keys need an IS NULL predicate. An unchanged value
cannot identify a row, even when every non-key assignment is unchanged."
  (let ((columns (pgoutput-relation-columns relation)) (first t))
    (unless (= (length columns) (length tuple))
      (error "pgoutput identity tuple width does not match relation metadata"))
    (loop for column in columns for value across tuple
          when (pgoutput-column-key-p column) do
            (unless first (write-string " AND " stream))
            (setf first nil)
            (write-string (pgoutput-column-name column) stream)
            (if (null value)
                (write-string " IS NULL" stream)
                (progn
                  (write-string " = " stream)
                  (logical-write-value-literal stream (pgoutput-column-type-oid column) value))))
    (when first (error "pgoutput relation has no replica identity"))))

(defun logical-write-update (stream relation old new)
  (format stream "UPDATE ~a SET " (pgoutput-relation-name relation))
  (let ((first t))
    (loop for column in (pgoutput-relation-columns relation) for value across new
          unless (eq value :unchanged-toast) do
            (unless first (write-string ", " stream))
            (setf first nil)
            (write-string (pgoutput-column-name column) stream)
            (write-string " = " stream)
            (logical-write-value-literal stream (pgoutput-column-type-oid column) value))
    (when first
      (let ((key (find-if #'pgoutput-column-key-p (pgoutput-relation-columns relation))))
        (unless key (error "pgoutput relation has no replica identity"))
        (format stream "~a = ~a" (pgoutput-column-name key) (pgoutput-column-name key)))))
  (write-string " WHERE " stream)
  (logical-write-key-predicate stream relation (or old new)))

(defun logical-write-delete (stream relation tuple)
  (format stream "DELETE FROM ~a WHERE " (pgoutput-relation-name relation))
  (logical-write-key-predicate stream relation tuple))

(defun logical-write-copy-insert (stream table columns row)
  (unless (= (length columns) (length row))
    (error "copy row width does not match its description"))
  (logical-write-insert-fields stream table columns row :copy))
