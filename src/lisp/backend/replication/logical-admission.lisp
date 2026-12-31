;;;; Measure publisher and subscriber frame limits before capturing large rows.

(in-package #:pg)

(defun logical-admission-measure-value (value type)
  "Count the subscriber field payload, excluding the length word.
Use the same binary negotiation as pgoutput. Text must be safe for Bind."
  (if (and *pgoutput-binary-bytea* (eq type :bytea))
      (pgoutput-emit-bytea nil value t)
      (pgoutput-emit-text-value nil value type t)))

(defun logical-admission-row (columns values)
  "Represent a row by field lengths, NIL for NULL and :UNCHANGED-TOAST.
An empty non-null value has length zero and still needs a parameter."
  (when values
    (unless (= (length columns) (length values)) (error "logical row width mismatch"))
    (let ((row (make-array (length values))))
      (loop for column in columns for value across values for index from 0
            do (setf (aref row index)
                     (cond ((eq value +null+) nil)
                           ((eq value +logical-unchanged-toast+) :unchanged-toast)
                           (t (logical-admission-measure-value value (getf column :type))))))
      row)))

(defun logical-admission-bound-query-size (writer)
  "Measure the Parse and Bind frames used by the native subscriber."
  (let* ((state (make-logical-bind-state :measuring-p t))
         (*logical-bind-state* state)
         (sql (with-output-to-string (stream) (funcall writer stream)))
         (count (logical-bind-state-count state))
         (bytes (logical-bind-state-bytes state))
         (parse-size (pg-client-parse-size sql count))
         (bind-size (+ (pg-client-bind-overhead count *pgoutput-binary-bytea*) bytes)))
    (declare (dynamic-extent state))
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
           (relation (make-pgoutput-relation :name name :columns subscriber-columns))
           (old (logical-admission-row columns (logical-change-old-values change)))
           (image (logical-change-new-values change))
           (new (logical-admission-row columns image))
           ;; Capture copies the row vector. Reuse its lengths only if the
           ;; complete copy image really has the same fields, including TOAST.
           (copy-row (if (and image full-new (= (length image) (length full-new))
                              (every #'eq image full-new))
                         new
                         (logical-admission-row columns full-new))))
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
                                (loop for size across copy-row when (integerp size) sum size))))
          (when (> data-row-size +max-query-message-size+)
            (error 'logical-transport-frame-overflow :format-control "large logical row exceeds the initial copy frame limit"))
          (logical-admission-bound-query-size
           (lambda (stream) (logical-write-copy-insert stream name subscriber-columns copy-row)))))))
  (values))
