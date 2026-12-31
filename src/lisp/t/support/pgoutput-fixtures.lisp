;;;; Independent materialized reference encoders and historic publication test selection.

(in-package #:pg)

(defun pgoutput-build-tuple (columns values &optional key-attnums unchanged-allowed-p)
  ;; logicalrep_write_tuple() preserves relation width for old key images.
  ;; ReorderBuffer's identity tuple has NULL in non-key attributes.
  (let ((payload (make-payload)))
    (unless (= (length values) (length columns))
      (error "logical row image no longer matches its relation schema"))
    (payload-push-u16 payload (length columns))
    (dolist (column columns)
      (let* ((attnum (getf column :attnum))
             (value (if (or (null key-attnums) (member attnum key-attnums))
                        (aref values (1- attnum))
                        +null+))
             (text (unless (eq value +logical-unchanged-toast+)
                     (pgoutput-value-text value (getf column :type)))))
        (cond ((eq value +logical-unchanged-toast+)
               (unless unchanged-allowed-p (error "invalid unchanged TOAST marker in pgoutput tuple"))
               (payload-push-byte payload (char-code #\u)))
              (text
               (let ((bytes (string->bytes text)))
                 (payload-push-byte payload (char-code #\t))
                 (payload-push-u32 payload (length bytes))
                 (payload-push payload bytes)))
              (t (payload-push-byte payload (char-code #\n))))))
    payload))

(defun pgoutput-build-row-change (change)
  (logical-validate-unchanged-toast change)
  (let* ((payload (make-payload))
         (keys (logical-change-key-attnums change))
         (relation-oid (logical-change-relation-oid change))
         (columns (logical-change-columns change)))
    (case (logical-change-kind change)
      (:insert
       (payload-push-byte payload (char-code #\I))
       (payload-push-u32 payload relation-oid)
       (payload-push-byte payload (char-code #\N))
       (payload-push payload
                     (pgoutput-build-tuple
                      columns (logical-change-new-values change))))
      (:update
       (payload-push-byte payload (char-code #\U))
       (payload-push-u32 payload relation-oid)
       (when (logical-change-old-values change)
         (payload-push-byte payload
                            (char-code (if keys #\K #\O)))
         (payload-push payload
                       (pgoutput-build-tuple
                        columns (logical-change-old-values change)
                        (and keys keys))))
       (payload-push-byte payload (char-code #\N))
       (payload-push payload
                     (pgoutput-build-tuple
                      columns (logical-change-new-values change) nil t)))
      (:delete
       (payload-push-byte payload (char-code #\D))
       (payload-push-u32 payload relation-oid)
       (payload-push-byte payload (char-code (if keys #\K #\O)))
       (payload-push payload
                     (pgoutput-build-tuple
                      columns (logical-change-old-values change)
                      (and keys keys))))
      (otherwise (error "unsupported logical change kind")))
    payload))

(defun standard-transaction-changes (transaction names)
  "Materialize selected changes for callers that require a list."
  (let ((changes nil))
    (standard-map-selected-changes transaction names
                                   (lambda (change) (push change changes)))
    (nreverse changes)))
