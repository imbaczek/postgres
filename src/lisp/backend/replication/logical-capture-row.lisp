;;;; Project row images and replica identities and admit them to logical capture.

(in-package #:pg)

(defun logical-live-column-slots (table)
  "Return physical offsets when the logical image needs compaction."
  (let ((columns (pg-class-columns table)))
    (when (some #'pg-column-dropped-p columns)
      (coerce (loop for column across columns for slot from 0
                    unless (pg-column-dropped-p column) collect slot)
              'vector))))

(defun logical-project-row (slots row)
  (if (and slots row)
      (map 'vector (lambda (slot) (aref row slot)) slots)
      row))

(defun logical-project-identity (slots keys)
  (if slots
      (loop for slot across slots for attnum from 1
            when (member (1+ slot) keys) collect attnum)
      keys))

(defun logical-relation-columns (table)
  "Number visible columns consecutively in the logical row descriptor."
  (loop with attnum = 0
        for column across (pg-class-columns table)
        unless (pg-column-dropped-p column)
          collect (list :attnum (incf attnum)
                        :name (copy-seq (pg-column-name column))
                        :type (pg-column-type column)
                        :typmod (pg-column-typmod column)
                        :notnull (pg-column-notnull column))))

(defun logical-relation-description (table)
  (list :oid (pg-class-oid table) :name (copy-seq (pg-class-name table))
        :columns (logical-relation-columns table)
        :key-attnums (copy-list (logical-project-identity
                                 (logical-live-column-slots table)
                                 (logical-table-replica-identity table)))))

(defun logical-capture-row-images (kind keys old-values new-values toast-reuse)
  "Copy SQL images, keeping identity fields and marking proven external reuse."
  (let ((old-image (and old-values (copy-seq old-values)))
        (new-image (and new-values (copy-seq new-values))))
    (when (and old-image keys)
      (loop for i below (length old-image)
            unless (member (1+ i) keys) do (setf (aref old-image i) +null+)))
    (when (and (eq kind :update) keys toast-reuse new-image)
      (unless (= (length toast-reuse) (length new-image))
        (error "logical TOAST reuse width does not match row"))
      (loop for pointer across toast-reuse for i from 0
            when (and pointer (not (member (1+ i) keys)))
              do (unless (heap-external-varlena-p pointer)
                   (error "invalid logical TOAST reuse pointer"))
                 (setf (aref new-image i) +logical-unchanged-toast+)))
    (dolist (image (list old-image new-image))
      (when (and image (find-if #'heap-external-varlena-p image))
        (error "unresolved external value in logical row image")))
    (values old-image new-image)))

(defun logical-varlena-text-expansion (type)
  "Bound the escaped text size by a multiple of the raw payload size, if known."
  (cond ((member type '(:text :varchar :json :bytea)) 2)
        ((member type '(:bool-array :int2-array :int4-array :int8-array
                        :text-array :varchar-array :uuid-array))
         ;; A bitmap byte can describe eight NULL elements, each rendering as
         ;; four letters and a comma. Non-NULL elements have a lower ratio.
         40)))

(defun logical-full-row-admission-needed-p (size table columns toast-reuse)
  "Conservatively include unchanged external values in the full-row bound."
  (or (> size +max-logical-transaction-bytes+)
      (and toast-reuse
           (loop with bound = size
                 for pointer across toast-reuse for column in columns
                 when pointer
                   do (let ((toast (pg-class-toast table)))
                        (unless toast
                          (ereport "XX001" "external value has no owning TOAST relation"))
                        (multiple-value-bind (stored raw) (toast-pointer-storage-size toast pointer)
                          (declare (ignore stored))
                          (let ((expansion (logical-varlena-text-expansion (getf column :type))))
                            (unless expansion (return t))
                            (incf bound (* expansion raw)))))
                      (when (> bound +max-logical-transaction-bytes+)
                        (return t))))))

(defun logical-array-admission-needed-p (size columns old-image new-image)
  "Require text preflight when individual array fields might exhaust the budget."
  (let ((may-expand-p (> (* size 40) +max-logical-transaction-bytes+))
        (bound size))
    (dolist (row (list old-image new-image))
      (when row
        (loop for column in columns for value across row
              for type = (getf column :type)
              when (and (heap-varlena-array-element-type type) (sql-array-p value))
                do (unless (logical-varlena-text-expansion type)
                     (return-from logical-array-admission-needed-p t))
                   (when may-expand-p
                     (let ((elements (sql-array-elements value)))
                       ;; The count covers nested delimiters and any fixed scalar
                       ;; spelling. Text may also need UTF-8 and escaped quotes.
                       (incf bound (+ 256 (* 64 (length elements))))
                       (when (member type '(:text-array :varchar-array))
                         (loop for item across elements for index from 0
                               do (when (zerop (logand index 4095)) (check-for-interrupts))
                               when (stringp item) do (incf bound (* 16 (length item)))))
                       (when (> bound +max-logical-transaction-bytes+)
                         (return-from logical-array-admission-needed-p t)))))))
    nil))

(defun logical-note-row-change (kind table &key old-values new-values toast-reuse full-new-values (publication-selection :unknown))
  "Capture a successful executor row operation for its current transaction.

PostgreSQL's logical decode path queues heap changes in DecodeInsert,
DecodeUpdate, and DecodeDelete; this subset already has decoded values in the
executor, so capture the same operation before transaction commit."
  (when (and *backend* (backend-xid *backend*)
             (logical-note-xid-mutation-needs-capture-p (backend-xid *backend*)))
    (logical-test-failpoint :before-logical-row-encode kind (pg-class-name table))
    (let* ((columns
             (logical-relation-columns table))
           (slots (logical-live-column-slots table))
           (physical-keys (logical-table-replica-identity table))
           (key-attnums (logical-project-identity slots physical-keys))
           (old-image nil)
           (new-image nil)
           (change (make-logical-change
                    :kind kind
                    :database-oid (database-oid (current-database))
                    :relation-oid (pg-class-oid table)
                    :relation-name (copy-seq (pg-class-name table))
                    :columns columns
                    :key-attnums key-attnums
                    :publication-selection publication-selection
                    :old-values old-image
                    :new-values new-image))
           (limit (+ +max-logical-event-bytes+
                     (if (string= (or (backend-application-name *backend*) "")
                                  "pg-lisp-subscribe-apply")
                         +max-logical-apply-headroom-bytes+
                         0))))
      (multiple-value-setq (old-image new-image)
        (logical-capture-row-images kind physical-keys old-values new-values toast-reuse))
      (setf old-image (logical-project-row slots old-image)
            new-image (logical-project-row slots new-image)
            toast-reuse (logical-project-row slots toast-reuse)
            (logical-change-old-values change) old-image
            (logical-change-new-values change) new-image)
      (logical-capture-change
       *backend* change limit
       :after-measure (lambda (size)
                        (when (or (logical-full-row-admission-needed-p size table columns toast-reuse)
                                  (logical-array-admission-needed-p size columns old-image new-image))
                          (let ((full-new (logical-project-row
                                           slots (if full-new-values (funcall full-new-values) new-values))))
                            (handler-case
                                (logical-validate-large-row-change change full-new)
                              (logical-transport-frame-overflow ()
                                (let ((*logical-admission-binary-bytea* t)
                                      (*pgoutput-binary-bytea* t))
                                  (logical-validate-large-row-change change full-new))
                                (logical-require-binary-bytea-for-xid
                                 (backend-xid *backend*) (logical-change-database-oid change))))))))))
  (values))
