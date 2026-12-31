;;;; Replica identity, publication filters and transaction-owned change capture.

(in-package #:pg)

(defun logical-identity-index-usable-p (index table)
  (let ((attnums (pg-index-columns index)))
    (and (null (pg-index-predicate index))
         (pg-index-valid-p index)
         (pg-index-unique-p index)
         attnums
         (every (lambda (attnum)
                  (<= 1 attnum (length (pg-class-columns table))))
                attnums)
         (or (pg-index-primary-p index)
             (pg-index-nulls-not-distinct-p index)
             (every (lambda (attnum)
                      (pg-column-notnull
                       (aref (pg-class-columns table) (1- attnum))))
                    attnums)))))

(defun logical-table-replica-identity (table &optional (indexes (table-indexes table)))
  "Choose the primary or otherwise unambiguous unique index for pgoutput K."
  (let* ((primary (find-if (lambda (index)
                             (and (pg-index-primary-p index)
                                  (logical-identity-index-usable-p index table)))
                           indexes))
         (index (or primary
                    (find-if (lambda (candidate)
                               (logical-identity-index-usable-p candidate table))
                             indexes))))
    (and index (copy-list (pg-index-columns index)))))

(defun logical-capture-publications (tables kind)
  "Freeze selection at the successful mutation's writer-lock linearization point."
  (unless (sb-thread:holding-mutex-p *write-lock*)
    (error "historic publication capture requires the writer lock"))
  (unless (member kind '(:insert :update :delete :truncate))
    (error "unsupported historic publication operation"))
  (sb-thread:with-mutex (*catalog-mutex*)
    (loop for table in tables
          collect
          (list :relation-oid (pg-class-oid table)
                :publications
                (sort
                 (loop for publication being the hash-values of (database-publications (current-database))
                       for entry = (publication-table-entry publication (pg-class-name table))
                       when (and entry (member kind (pg-publication-publish-actions publication)))
                         collect (list :name (copy-seq (pg-publication-name publication))
                                       :oid (pg-publication-oid publication)
                                       :generation (or (pg-publication-generation publication) 0)
                                       :unsupported (not (null (getf entry :filter)))))
                 #'string< :key (lambda (entry) (getf entry :name)))))))

(defun logical-capture-encoded-event (backend encoded total)
  "Own one freshly encoded event through BACKEND's transaction lifetime."
  (let ((spool (sb-sys:without-interrupts
                 (or (backend-logical-spool backend)
                     (setf (backend-logical-spool backend) (make-logical-spool))))))
    (logical-spool-append spool encoded)
    (setf (backend-logical-change-bytes backend) total))
  (values))

(defun logical-capture-change (backend change limit &key after-measure)
  "Encode CHANGE into BACKEND's spool within its per-event budget."
  (let ((spool (sb-sys:without-interrupts
                 (or (backend-logical-spool backend)
                     (setf (backend-logical-spool backend) (make-logical-spool))))))
    (let ((size (logical-spool-append-change
                 spool change limit :after-measure after-measure)))
      (incf (backend-logical-change-bytes backend) size)))
  (values))

(defun logical-encode-transaction-schema (oid before after)
  "Serialize one full schema and omit copies of unchanged schema sections."
  (catalog-readable-data-string
   (list :version 1 :database-oid oid :schema-before before
         :schema-after
         (loop for (key entries) on after by #'cddr
               append (list key (if (equal entries (getf before key))
                                    :unchanged
                                    entries))))))

(defun logical-append-transaction-schema (backend oid before after)
  "Append the commit-wide contract while the source catalog image is locked."
  (let ((change (make-logical-change
                 :kind :transaction-ddl :database-oid oid
                 :event-payload (logical-encode-transaction-schema oid before after))))
    (logical-capture-change backend change +max-logical-transaction-bytes+)
    (logical-preflight-spool (backend-logical-spool backend) :force-fragments t)))

(defun logical-note-transaction-event (kind payload &key (publication-selection :unknown))
  "Capture a transactional utility event such as TRUNCATE before XID commit."
  (when (and *backend* (backend-xid *backend*)
             (logical-note-xid-mutation-needs-capture-p (backend-xid *backend*)))
    (unless (eq kind :truncate)
      (error "unsupported logical transaction event ~a" kind))
    (let* ((text (with-output-to-string (stream)
                   (with-standard-io-syntax
                     (let ((*print-readably* t) (*print-pretty* nil))
                       (prin1 payload stream)))))
           (change (make-logical-change
                    :kind kind :publication-selection publication-selection
                    :database-oid (database-oid (current-database))
                    :event-payload text)))
      (logical-capture-change *backend* change +max-logical-transaction-bytes+)
      change)))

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

(declaim (ftype function logical-validate-large-row-change))

(declaim (special *logical-admission-binary-bytea* *pgoutput-binary-bytea*))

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
