;;;; Measure publisher and subscriber frame limits before capturing large rows.

(in-package #:pg)

(defun logical-admission-measure-value (value type)
  "Measure the emitted pgoutput text and SQL quote expansion in bounded blocks."
  (if (eq type :bytea)
      (make-logical-admission-value :bytes (if *logical-admission-binary-bytea* (length value) (+ 2 (* 2 (length value)))) :quotes 0)
      (let ((header 4) (bytes 0) (quotes 0))
        (labels ((measure-byte (byte)
                   (if (plusp header)
                       (decf header)
                       (progn
                         (when (zerop byte) (error "logical value contains a zero byte"))
                         (incf bytes)
                         (when (= byte 39) (incf quotes))))))
          (pgoutput-emit-text-value
           (lambda (part)
             (if (integerp part) (measure-byte part)
                 (loop for byte across part do (measure-byte byte))))
           value type))
        (unless (zerop header) (error "invalid pgoutput text field"))
        (make-logical-admission-value :bytes bytes :quotes quotes))))

(defun logical-admission-row (columns values)
  "Project source values into small, measured subscriber literals."
  (when values
    (unless (= (length columns) (length values)) (error "logical row width mismatch"))
    (coerce (loop for column in columns for value across values
                  collect (cond ((eq value +null+) nil)
                                ((eq value +logical-unchanged-toast+) :unchanged-toast)
                                (t (logical-admission-measure-value value (getf column :type)))))
            'vector)))

(defun logical-admission-query-size (writer)
  "Measure WRITER with exactly the same SQL grammar as the subscriber."
  (pg-client-query-plan-size (make-pg-client-query-plan :writer writer)))

(defun logical-admission-bound-query-size (writer)
  "Measure the Parse and Bind frames used by the native subscriber."
  (let* ((*logical-admission-bind-state* (cons 0 0))
         (sql (with-output-to-string (stream) (funcall writer stream)))
         (count (car *logical-admission-bind-state*))
         (bytes (cdr *logical-admission-bind-state*))
         (parse-size (+ 8 (* 4 count) (logical-utf8-size-bounded sql)))
         (bind-size (+ 12 (* (if *logical-admission-binary-bytea* 6 4) count) bytes)))
    (unless (and (<= count #xffff) (<= parse-size +max-query-message-size+)
                 (<= bind-size +max-query-message-size+))
      (error 'logical-transport-frame-overflow :format-control "large logical row exceeds subscriber Bind frame limit"))
    bind-size))

(defun logical-validate-large-row-change (change full-new)
  "Reject a large row that cannot fit the native replication and copy frames."
  (let* ((columns (logical-change-columns change))
         (keys (logical-change-key-attnums change))
         (name (logical-change-relation-name change)))
    (unless (and (or keys (eq :insert (logical-change-kind change)))
                 (logical-simple-identifier-p name)
                 (every (lambda (column)
                          (and (logical-simple-identifier-p (getf column :name))
                               (logical-type-supported-p (pgoutput-type-oid (getf column :type)))))
                        columns))
      (error "large logical row requires a supported replica identity and schema"))
    (let* ((wire-size (pgoutput-row-change-size change))
           (subscriber-columns
             (mapcar (lambda (column)
                       (make-pgoutput-column :name (getf column :name)
                                             :type-oid (pgoutput-type-oid (getf column :type))
                                             :key-p (not (null (member (getf column :attnum) keys)))
                                             :typmod (getf column :typmod)))
                     columns))
           (relation (make-pgoutput-relation
                      :name name :columns subscriber-columns
                      :key-columns (remove-if-not #'pgoutput-column-key-p subscriber-columns)))
           (old (logical-admission-row columns (logical-change-old-values change)))
           (new (logical-admission-row columns (logical-change-new-values change)))
           (copy-row (logical-admission-row columns full-new)))
      (when (> (+ 4 25 wire-size) +max-query-message-size+)
        (error 'logical-transport-frame-overflow :format-control "large logical row exceeds the subscriber replication frame limit"))
      (logical-admission-bound-query-size
       (lambda (stream)
         (case (logical-change-kind change)
           (:insert (logical-write-insert stream relation new))
           (:update (logical-write-update stream relation old new))
           (:delete (logical-write-delete stream relation old))
           (otherwise (error "invalid large logical row kind")))))
      (when copy-row
        (let ((data-row-size (+ 6 (* 4 (length copy-row))
                                (loop for value across copy-row
                                      when (logical-admission-value-p value)
                                        sum (logical-admission-value-bytes value))))
              (client-columns
                (mapcar (lambda (column)
                          (make-pg-client-column :name (pgoutput-column-name column)
                                                 :type-oid (pgoutput-column-type-oid column)))
                        subscriber-columns)))
          (when (> data-row-size +max-query-message-size+)
            (error 'logical-transport-frame-overflow :format-control "large logical row exceeds the initial copy frame limit"))
          (logical-admission-bound-query-size
           (lambda (stream) (logical-write-copy-insert stream name client-columns copy-row)))))))
  (values))
