;;;; Prepare an isolated catalog image and publish it with the transaction's WAL.

(in-package #:pg)

(defun catalog-transaction-adjust-index-membership (database transaction)
  "Set the index lists in a detached catalog image without editing admitted tables."
  (let ((removals (make-hash-table :test #'eql))
        (additions (make-hash-table :test #'eql)))
    (maphash
     (lambda (key entry)
       (when (eq (car key) :index)
         (let ((base (catalog-transaction-entry-base entry))
               (index (catalog-transaction-entry-object entry)))
           (when base
             (push (pg-index-oid base) (gethash (pg-index-table-oid base) removals)))
           (when index
             (push (pg-index-oid index) (gethash (pg-index-table-oid index) additions))))))
     (catalog-transaction-names transaction))
    (let ((tables (database-tables database)))
      (maphash
       (lambda (name table)
         (let* ((oid (pg-class-oid table))
                (removed (gethash oid removals))
                (added (gethash oid additions)))
           (when (or removed added)
             (let ((copy (copy-structure table)))
               (setf (pg-class-indexes copy)
                     (union (remove-if (lambda (id) (member id removed :test #'eql))
                                       (pg-class-indexes table))
                            added :test #'eql))
               (setf (gethash name tables) copy)))))
       tables)))
  (values))

(defun catalog-transaction-prepare-database (transaction database)
  "Prepare a detached catalog image while holding the catalog and write locks."
  (let ((tables (catalog-transaction-validate transaction database))
        (view (copy-database database)))
    (setf (database-tables view) tables
          (database-indexes view) (catalog-transaction-merged-name-map transaction :index)
          (database-publications view) (catalog-transaction-publications transaction database))
    (when (loop for key being the hash-keys of (catalog-transaction-names transaction)
                  thereis (eq (car key) :routine))
      (setf (database-routines view) (catalog-transaction-merged-name-map transaction :routine))
      (index-database-routines view))
    (when (loop for key being the hash-keys of (catalog-transaction-names transaction)
                  thereis (eq (car key) :sequence))
      (setf (database-sequences view) (catalog-transaction-merged-name-map transaction :sequence)))
    (when (loop for key being the hash-keys of (catalog-transaction-names transaction)
                  thereis (eq (car key) :language-acl))
      (setf (database-language-acls view) (catalog-transaction-merged-name-map transaction :language-acl)))
    (when (loop for key being the hash-keys of (catalog-transaction-names transaction)
                  thereis (eq (car key) :native-routine-namespace))
      (setf (database-native-routine-namespaces view)
            (catalog-transaction-merged-name-map transaction :native-routine-namespace)))
    (validate-staged-native-routine-identities transaction view)
    (catalog-transaction-adjust-index-membership view transaction)
    (when (nth-value 1 (validate-partition-catalog view))
      (reject-active-logical-subscriber view))
    (validate-catalog-foreign-key-dependencies view)
    (validate-catalog-sequence-drops transaction view)
    (validate-catalog-regclass-drops transaction view)
    (validate-staged-regclass-references transaction view)
    view))

(defun catalog-transaction-deferred-deletes (transaction view)
  "Find displaced committed nodes that the prepared catalog no longer owns."
  (let ((nodes (make-hash-table :test #'eql)))
    (maphash (lambda (key entry)
               (declare (ignore key))
               (dolist (node (catalog-relation-storage-nodes (catalog-transaction-entry-base entry)))
                 (setf (gethash node nodes) t)))
             (catalog-transaction-names transaction))
    (when (plusp (hash-table-count nodes))
      (flet ((retain (name object)
               (declare (ignore name))
               (dolist (node (catalog-relation-storage-nodes object))
                 (remhash node nodes))))
        (maphash #'retain (database-tables view))
        (maphash #'retain (database-indexes view))))
    (sort (loop for node being the hash-keys of nodes collect node) #'<)))

(defun reset-table-storage-p (table reset-nodes)
  (member (pg-class-relfilenode table) reset-nodes :test #'eql))

(defun catalog-invalidate-reset-table-statistics (view reset-nodes)
  "Advance heap identities in VIEW and clear their superseded statistics."
  (let ((changed nil))
    (when reset-nodes
      (maphash
       (lambda (name table)
         (when (reset-table-storage-p table reset-nodes)
           (let ((copy (copy-pg-class table)))
             (incf (pg-class-heap-generation copy))
             (when (pg-class-toast copy)
               (let ((toast (copy-pg-toast (pg-class-toast copy))))
                 (setf (pg-toast-vacuum-page-estimate toast) nil
                       (pg-class-toast copy) toast)))
             (setf (pg-class-vacuum-page-estimate copy) nil
                   (pg-class-statistics copy) nil
                   (gethash name (database-tables view)) copy
                   changed t))))
       (database-tables view)))
    changed))

(defun catalog-transaction-prepare-wal
    (transaction database &key reset-nodes (catalog-required-p t) (allocate #'make-catalog-octets))
  "Return a validated catalog WAL payload and its detached database."
  (let ((view (catalog-transaction-prepare-database transaction database)))
    (when (or (catalog-invalidate-reset-table-statistics view reset-nodes)
              catalog-required-p)
      (let ((deletes (catalog-transaction-deferred-deletes transaction view)))
        (values (catalog-image-bytes view (lambda (size)
                                            (wal-encode-catalog-prefix size deletes :allocate-payload allocate)))
                view)))))

(defun catalog-transaction-prepare-live-tables (transaction database view)
  "Reuse admitted table descriptors for derived metadata and index membership changes.
Row array changes rebase on the live descriptor. Locked metadata edits
keep the relation gate and require an unchanged heap generation."
  (let ((updates nil)
        (staged (catalog-transaction-names transaction))
        (tables (database-tables view)))
    (maphash
     (lambda (name table)
       (let ((prior (gethash name (database-tables database))))
         (when (and prior (not (eq prior table)))
           (let ((entry (gethash (cons :table name) staged)))
             (when (or (null entry)
                       (case (catalog-transaction-entry-metadata-change entry)
                         (:row-array t)
                         (:locked-metadata
                          (= (pg-class-heap-generation prior) (pg-class-heap-generation table)))))
               (push (cons prior table) updates)
               (setf (gethash name tables) prior))))))
     tables)
    updates))

(defun catalog-install-live-table-update (prior prepared)
  "Install prepared fields on the retained descriptor at durable publication.
Until then readers continue to see the committed fields."
  (setf (pg-class-owner prior) (pg-class-owner prepared)
        (pg-class-acl prior) (pg-class-acl prepared)
        (pg-class-foreign-keys prior) (pg-class-foreign-keys prepared)
        (pg-class-indexes prior) (pg-class-indexes prepared)
        (pg-class-row-array-name prior) (pg-class-row-array-name prepared)
        (pg-class-autovacuum-options prior) (pg-class-autovacuum-options prepared)
        (pg-class-definition-revision prior) (pg-class-definition-revision prepared)
        (pg-class-statistics prior) (pg-class-statistics prepared)
        (pg-class-partition-autoanalyze-pending-p prior)
        (pg-class-partition-autoanalyze-pending-p prepared)
        (pg-class-heap-generation prior) (pg-class-heap-generation prepared)
        (pg-class-vacuum-page-estimate prior) (pg-class-vacuum-page-estimate prepared))
  (when (pg-class-toast prior)
    (setf (pg-toast-vacuum-page-estimate (pg-class-toast prior))
          (pg-toast-vacuum-page-estimate (pg-class-toast prepared)))))

(defun prepare-catalog-logical-commit (backend transaction database view changes)
  "Check the subscriber contract and attach the publisher contract before sealing WAL."
  (let ((apply-state (catalog-transaction-logical-apply-state transaction))
        (capture-p (catalog-transaction-captured-ddl-p transaction)))
    (when (and apply-state (not (consp apply-state)))
      (ereport "08P01" "missing transactional logical DDL schema contract"))
    (when (or apply-state capture-p)
      (let* ((before (logical-current-schema-contract-under-write-lock database))
             (after (if (catalog-transaction-has-changes-p transaction)
                        (logical-current-schema-contract-under-write-lock view)
                        before)))
        (when (and apply-state
                   (not (and (equal (getf apply-state :schema-before) before)
                             (equal (getf apply-state :schema-after) after))))
          (ereport "55000" "subscriber schema differs from publisher transaction contract"))
        (when capture-p
          (return-from prepare-catalog-logical-commit
            (logical-append-transaction-schema backend (database-oid database) before after)))))
    changes))

(defun commit-backend-wal (backend xid completion changes source local-durability on-durable on-accepted)
  "Commit the backend's WAL, installing any live catalog at the local visibility boundary."
  (let* ((transaction (backend-catalog-transaction backend))
         (drops (when transaction (catalog-transaction-deferred-provisional-drops transaction))))
    (when drops
      ;; Final commit ends every savepoint before retiring its retained forks.
      (setf (backend-savepoints backend) nil)
      (dolist (node drops)
        (catalog-transaction-drop-provisional-storage node))
      (setf (catalog-transaction-deferred-provisional-drops transaction) nil)))
  (let* ((transaction (backend-catalog-transaction backend))
         (catalog-required-p (or (catalog-transaction-has-changes-p transaction)
                                 (catalog-transaction-captured-ddl-p transaction)
                                 (and transaction (catalog-transaction-logical-apply-state transaction))))
         (reset-nodes (when *wal-ready* (backend-main-fork-replacement-nodes backend)))
         ;; Only actual staged DDL needs admission against logical slots.
         (catalog-database-oid
           (when (or catalog-required-p
                     (and transaction (catalog-transaction-staged-ddl-p transaction)))
             (database-oid (catalog-transaction-database transaction)))))
    (block prepare-catalog
      (when (or catalog-required-p reset-nodes)
        (with-write-catalog-locks
          (let* ((database (current-database))
                 (view-transaction
                   (when (or catalog-required-p
                             (loop for table being the hash-values of (database-tables database)
                                     thereis (reset-table-storage-p table reset-nodes)))
                     (or transaction (make-catalog-transaction database)))))
            (unless view-transaction (return-from prepare-catalog))
            (with-catalog-publication-buffer (allocate)
              (multiple-value-bind (payload view)
                  (catalog-transaction-prepare-wal view-transaction database
                                                   :allocate #'allocate
                                                   :reset-nodes reset-nodes
                                                   :catalog-required-p catalog-required-p)
                (when payload
                  (let ((changes (prepare-catalog-logical-commit backend view-transaction database view changes))
                        (freeze-horizons (multiple-value-list (catalog-compute-oldest-relfrozenxid view)))
                        (updates (catalog-transaction-prepare-live-tables view-transaction database view))
                        (fresh-nodes (loop for node being the hash-keys of
                                                                        (catalog-transaction-provisional-nodes view-transaction)
                                           collect node)))
                    (return-from commit-backend-wal
                      (multiple-value-prog1
                          (wal-commit-transaction
                           xid
                           (lambda (end)
                             ;; Publish the durable image with XIP removal, keeping
                             ;; existing descriptor identities for admitted waiters.
                             (sb-thread:with-mutex (*xid-lock*)
                               (dolist (update updates)
                                 (catalog-install-live-table-update (car update) (cdr update)))
                               (setf (database-tables database) (database-tables view)
                                     (database-indexes database) (database-indexes view)
                                     (database-routines database) (database-routines view)
                                     (database-routine-oid-index database) (database-routine-oid-index view)
                                     (database-routine-name-index database) (database-routine-name-index view)
                                     (database-sequences database) (database-sequences view)
                                     (database-publications database) (database-publications view)
                                     (database-language-acls database) (database-language-acls view)
                                     (database-native-routine-namespaces database)
                                     (database-native-routine-namespaces view)
                                     *catalog-oldest-relfrozenxid* (first freeze-horizons)
                                     *catalog-earliest-table-freeze-deadline* (second freeze-horizons)
                                     *active-xids* (delete xid *active-xids* :test #'eql))
                               (incf *catalog-durable-generation*))
                             (funcall completion end))
                           :logical-changes changes :source-id source :local-durability :flush
                           :terminal-durable-function on-durable :accepted-function on-accepted
                           :catalog-payload payload :catalog-create-nodes fresh-nodes
                           :catalog-database-oid catalog-database-oid
                           :catalog-logical-ddl (catalog-transaction-logical-ddl-p view-transaction))
                        ;; Expose replacement counters with their descriptors. The
                        ;; normal postcommit path finds the journal consumed.
                        (publish-maintenance-changes backend t)))))))))))
    (macrolet ((publish-rows (&rest admission)
                 `(wal-commit-transaction xid completion :logical-changes changes :source-id source
                                                         :local-durability local-durability
                                                         :terminal-durable-function on-durable
                                                         :accepted-function on-accepted
                                                         ,@admission)))
      (if catalog-database-oid
          (publish-rows :catalog-database-oid catalog-database-oid)
          (publish-rows)))))
