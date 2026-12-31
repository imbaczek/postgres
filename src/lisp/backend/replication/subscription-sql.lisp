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

(defun logical-row-values-for-columns (tuple columns)
  (unless (= (length tuple) (length columns))
    (error "pgoutput tuple width does not match relation metadata"))
  (loop for column in columns
        for value across tuple
        collect (cons (pgoutput-column-name column)
                      (cons (pgoutput-column-type-oid column) value))))

(defun logical-pgoutput-key-values (relation tuple)
  "Project a relation-width tuple onto its replica identity columns."
  (unless (= (length tuple) (length (pgoutput-relation-columns relation)))
    (error "pgoutput identity tuple width does not match relation metadata"))
  (unless (pgoutput-relation-key-columns relation)
    (error "pgoutput relation has no replica identity"))
  (coerce (loop for column in (pgoutput-relation-columns relation)
                for value across tuple
                when (pgoutput-column-key-p column) collect value)
          'vector))

(defun logical-write-insert (stream relation tuple)
  (logical-validate-pgoutput-tuple relation tuple nil)
  (let ((values (logical-row-values-for-columns tuple (pgoutput-relation-columns relation))))
    (format stream "INSERT INTO ~a (" (pgoutput-relation-name relation))
    (loop for entry in values for first = t then nil do
      (unless first (write-string ", " stream)) (write-string (car entry) stream))
    (write-string ") VALUES (" stream)
    (loop for entry in values for first = t then nil do
      (unless first (write-string ", " stream))
      (logical-write-value-literal stream (cadr entry) (cddr entry)))
    (write-char #\) stream)))

(defun logical-write-key-predicate (stream tuple columns)
  (loop for entry in (logical-row-values-for-columns tuple columns) for first = t then nil do
    (unless first (write-string " AND " stream))
    (write-string (car entry) stream)
    (if (null (cddr entry)) (write-string " IS NULL" stream)
        (progn (write-string " = " stream)
               (logical-write-value-literal stream (cadr entry) (cddr entry))))))

(defun logical-write-update (stream relation old new)
  (format stream "UPDATE ~a SET " (pgoutput-relation-name relation))
  (let ((first t))
    (loop for column in (pgoutput-relation-columns relation) for value across new
          unless (eq value :unchanged-toast) do
            (unless first (write-string ", " stream))
            (setf first nil)
            (format stream "~a = " (pgoutput-column-name column))
            (logical-write-value-literal stream (pgoutput-column-type-oid column) value))
    (when first
      (let ((key (first (pgoutput-relation-key-columns relation))))
        (unless key (error "pgoutput relation has no replica identity"))
        (format stream "~a = ~a" (pgoutput-column-name key) (pgoutput-column-name key)))))
  (write-string " WHERE " stream)
  (logical-write-key-predicate stream (logical-pgoutput-key-values relation (or old new))
                               (pgoutput-relation-key-columns relation)))

(defun logical-write-delete (stream relation tuple)
  (format stream "DELETE FROM ~a WHERE " (pgoutput-relation-name relation))
  (logical-write-key-predicate stream (logical-pgoutput-key-values relation tuple)
                               (pgoutput-relation-key-columns relation)))

(defun logical-copy-insert-query (table columns row)
  (format nil "INSERT INTO ~a (~{~a~^, ~}) VALUES (~{~a~^, ~})"
          table (mapcar #'pg-client-column-name columns)
          (loop for column in columns
                for value across row
                collect (logical-source-value-literal
                         (pg-client-column-type-oid column) value :copy))))

(defun logical-copy-check-query-size (query)
  "Reject a Simple Query frame that the target cannot accept."
  (when (> (+ 5 (logical-utf8-size-bounded query)) +max-query-message-size+)
    (error "initial-copy row exceeds the target query frame limit (~d bytes)"
           +max-query-message-size+))
  query)

(defun logical-write-copy-insert (stream table columns row)
  (format stream "INSERT INTO ~a (" table)
  (loop for column in columns for first = t then nil do
    (unless first (write-string ", " stream))
    (write-string (pg-client-column-name column) stream))
  (write-string ") VALUES (" stream)
  (loop for column in columns for value across row for first = t then nil do
    (unless first (write-string ", " stream))
    (logical-write-value-literal stream (pg-client-column-type-oid column) value :copy))
  (write-char #\) stream))

(defun logical-row-insert-sql (relation tuple)
  (logical-validate-pgoutput-tuple relation tuple nil)
  (let* ((columns (pgoutput-relation-columns relation))
         (values (logical-row-values-for-columns tuple columns)))
    (format nil "INSERT INTO ~a (~{~a~^, ~}) VALUES (~{~a~^, ~})"
            (pgoutput-relation-name relation)
            (mapcar #'car values)
            (mapcar (lambda (entry)
                      (logical-source-value-literal
                       (cadr entry) (cddr entry) :pgoutput))
                    values))))

(defun logical-row-key-predicate (tuple columns)
  (let ((entries (logical-row-values-for-columns tuple columns)))
    (format nil "~{~a~^ AND ~}"
            (mapcar (lambda (entry)
                      (if (null (cddr entry))
                          (format nil "~a IS NULL" (car entry))
                          (format nil "~a = ~a" (car entry)
                                  (logical-source-value-literal
                                   (cadr entry) (cddr entry) :pgoutput))))
                    entries))))

(defun logical-update-set-clause (relation new-tuple)
  "Render changed fields, retaining the target's unchanged external values."
  (logical-validate-pgoutput-tuple relation new-tuple t)
  (let ((assignments
          (loop for column in (pgoutput-relation-columns relation)
                for value across new-tuple
                unless (eq value :unchanged-toast)
                  collect (format nil "~a = ~a"
                                  (pgoutput-column-name column)
                                  (logical-source-value-literal
                                   (pgoutput-column-type-oid column) value :pgoutput)))))
    (unless assignments
      (let ((key (first (pgoutput-relation-key-columns relation))))
        (unless key (error "pgoutput relation has no replica identity"))
        (push (format nil "~a = ~a" (pgoutput-column-name key)
                      (pgoutput-column-name key)) assignments)))
    (format nil "~{~a~^, ~}" assignments)))
