;;;; Capture publication membership and transaction-wide schema events.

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

(defun logical-identity-index (table indexes)
  "Prefer the default replica identity, falling back only for private streams."
  (let ((primary (table-primary-index table indexes)))
    (or (and primary (logical-identity-index-usable-p primary table) primary)
        (find-if (lambda (candidate) (logical-identity-index-usable-p candidate table)) indexes))))

(defun logical-table-replica-identity (table &optional (indexes (table-indexes table)))
  "Return a private copy of the key slots needed for logical capture."
  (let ((index (logical-identity-index table indexes)))
    (and index (copy-list (pg-index-columns index)))))

(defun check-publication-filter-identity (filter keys table kind)
  "CheckCmdReplicaIdentity needs to reconstruct OLD using the default key.
A missing column is an error even in a publication which also publishes inserts."
  (when (and filter
             (some-local-plan-expression
              (lambda (node descend)
                (declare (ignore descend))
                (and (eq (first node) :col) (not (member (second node) keys))))
              filter))
    (ereport "42P10" "cannot ~a table ~s"
             (if (eq kind :update) "update" "delete from") (pg-class-name table)
             :detail "Column used in the publication WHERE expression is not part of the replica identity.")))

(defun require-publication-identity (table kind keys)
  (unless keys
    (ereport "55000" "cannot ~a table ~s because it does not have a replica identity and publishes ~as"
             (if (eq kind :update) "update" "delete from") (pg-class-name table)
             (if (eq kind :update) "update" "delete"))))

(defun check-publication-change (table kind publications)
  "Check eligibility before the first row, independently of slot activity.
An invalid filter takes precedence over an absent identity across publications."
  (let ((published nil) (keys nil))
    (loop for publication being the hash-values of publications
          when (member kind (pg-publication-publish-actions publication))
            do (let ((entry (publication-table-entry publication table)))
                 (when entry
                   (unless published
                     (let ((primary (table-primary-index table)))
                       (setf published t keys (when primary (pg-index-columns primary)))))
                   (check-publication-filter-identity (getf entry :filter) keys table kind))))
    (when published (require-publication-identity table kind keys))))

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
                 (loop for publication being the hash-values of (visible-publications)
                       for entry = (publication-table-entry publication table)
                       when (and entry (member kind (pg-publication-publish-actions publication)))
                         collect (let ((member (list :name (copy-seq (pg-publication-name publication))
                                                     :oid (pg-publication-oid publication)
                                                     :generation (or (pg-publication-generation publication) 0)
                                                     :filter-result nil)))
                                   ;; Capture the immutable expression here. Evaluate after
                                   ;; releasing catalog and page locks, before projection.
                                   (when (and (not (eq kind :truncate)) (getf entry :filter))
                                     (setf (getf member :filter) (getf entry :filter)))
                                   member))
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
    (let* ((text (catalog-readable-data-string payload))
           (change (make-logical-change
                    :kind kind :publication-selection publication-selection
                    :database-oid (database-oid (current-database))
                    :event-payload text)))
      (logical-capture-change *backend* change +max-logical-transaction-bytes+)
      change)))
