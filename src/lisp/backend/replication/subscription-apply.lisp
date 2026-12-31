;;;; Match live relation metadata and apply selected DML to the target.

(in-package #:pg)

(defun logical-relation-key-signature (relation)
  (format nil "~{~d~^,~}"
          (loop for column in (pgoutput-relation-columns relation)
                for attnum from 1
                when (pgoutput-column-key-p column)
                  collect attnum)))

(defun logical-validate-stream-relation (runtime relation)
  (let* ((options (logical-subscription-runtime-options runtime))
         (name (pgoutput-relation-name relation)))
    (unless (member name (logical-subscription-options-tables options) :test #'string=)
      (when (eq (logical-subscription-options-mode options) :standard)
        (error "standard source emitted unconfigured relation ~a" name))
      (return-from logical-validate-stream-relation nil))
    (unless (string= (pgoutput-relation-namespace relation) "public")
      (error "allowlisted relation ~a is outside the supported public schema" name))
    (unless (pgoutput-relation-key-columns relation)
      (error "allowlisted table ~a has no usable source replica identity" name))
    (multiple-value-bind (rows target-columns tag)
        (pg-client-query
         (logical-subscription-runtime-target runtime)
         (format nil "SELECT * FROM ~a LIMIT 0" name))
      (declare (ignore rows tag))
      (logical-validate-client-schema
       name
       (mapcar (lambda (column)
                 (make-pg-client-column :name (pgoutput-column-name column)
                                        :type-oid (pgoutput-column-type-oid column)
                                        :typmod (pgoutput-column-typmod column)))
               (pgoutput-relation-columns relation))
       target-columns)
      (unless (string= (logical-relation-key-signature relation)
                       (funcall (if (eq (logical-subscription-options-mode options) :standard)
                                    #'logical-standard-key-signature
                                    #'logical-table-identity-signature)
                                (logical-subscription-runtime-target runtime) name))
        (error "source and target replica identities differ for table ~a" name))
      (setf (gethash name
                     (logical-subscription-runtime-validated-relations runtime)) t))))

(defun logical-relation-selected-p (runtime relation)
  (and (member (pgoutput-relation-name relation)
               (logical-subscription-options-tables
                (logical-subscription-runtime-options runtime))
               :test #'string=)
       (gethash (pgoutput-relation-name relation)
                (logical-subscription-runtime-validated-relations runtime))))

(defun logical-apply-insert-tuple (runtime relation tuple)
  (when (logical-relation-selected-p runtime relation)
    (logical-validate-pgoutput-tuple relation tuple nil)
    (unless (= (length tuple) (length (pgoutput-relation-columns relation)))
      (error "pgoutput INSERT tuple is not a full row"))
    (logical-target-query (logical-subscription-runtime-target runtime)
                          (logical-bound-query
                           (lambda (stream) (logical-write-insert stream relation tuple))))))

(defun logical-apply-update-tuples (runtime relation old-tuple new-tuple kind)
  (when (logical-relation-selected-p runtime relation)
    (when old-tuple (logical-validate-pgoutput-tuple relation old-tuple nil))
    (logical-validate-pgoutput-tuple relation new-tuple t)
    (when (char= kind #\O) (error "REPLICA IDENTITY FULL is not supported"))
    (unless (= (length new-tuple) (length (pgoutput-relation-columns relation)))
      (error "pgoutput UPDATE tuple is not a full row"))
    (when (find :unchanged-toast (logical-pgoutput-key-values relation (or old-tuple new-tuple)))
      (error "unchanged TOAST value cannot be used here"))
    (let ((tag (nth-value 2
                          (logical-target-query
                           (logical-subscription-runtime-target runtime)
                           (logical-bound-query
                            (lambda (stream)
                              (logical-write-update stream relation old-tuple new-tuple)))))))
      (logical-assert-one-row-affected tag "UPDATE"))))

(defun logical-apply-delete-tuple (runtime relation tuple kind)
  (when (logical-relation-selected-p runtime relation)
    (logical-validate-pgoutput-tuple relation tuple nil)
    (unless (char= kind #\K)
      (error "allowlisted table ~a requires a pgoutput K identity tuple"
             (pgoutput-relation-name relation)))
    (let ((tag (nth-value 2
                          (logical-target-query
                           (logical-subscription-runtime-target runtime)
                           (logical-bound-query
                            (lambda (stream) (logical-write-delete stream relation tuple)))))))
      (logical-assert-one-row-affected tag "DELETE"))))
