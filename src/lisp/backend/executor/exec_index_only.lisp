;;;; exec_index_only.lisp -- Visibility checks for B-tree leaf returns.

(in-package #:pg)

(defstruct (index-only-visibility (:constructor %make-index-only-visibility))
  table index heap-node heap-generation index-node incarnation
  snapshot registration generation lease
  (handle (make-buf-page-handle)) map-block)

(defun index-only-storage-eligible-p (heap node)
  "The VM describes committed storage on the primary. Most readers
have no private forks, so test the transaction once before looking up
the individual relations."
  (and *wal-ready* (not *wal-page-batch*) (not (recovery-in-progress-p))
       (or (not (transaction-has-relation-replacements-p *backend*))
           (not (or (current-relation-replacement heap :main)
                    (current-relation-replacement heap :visibility)
                    (current-relation-replacement node :main))))))

(defun open-index-only-visibility (table index snapshot lease)
  "Tie the visibility proof to the fresh index descent. A detached TID
stream and a buffered bitmap have no lease covering their original read."
  (let ((heap (pg-class-relfilenode table))
        (node (pg-index-relfilenode index))
        (registration (find snapshot *statement-snapshot-registrations*
                            :key #'snapshot-registration-snapshot :test #'eq)))
    (when (and (eq snapshot *current-snapshot*)
               heap (index-only-capable-p index)
               (eql (pg-class-oid table) (pg-index-table-oid index))
               (index-only-storage-eligible-p heap node)
               registration (snapshot-registration-active-p registration)
               lease (btree-read-lease-active-p lease)
               (eq (btree-read-lease-thread lease) sb-thread:*current-thread*)
               (not (btree-read-lease-writer-reentrant-p lease))
               (eq (btree-read-lease-lock-state lease) (btree-relation-lock node)))
      (%make-index-only-visibility
       :table table :index index :heap-node heap
       :heap-generation (pg-class-heap-generation table) :index-node node
       :incarnation *wal-storage-incarnation* :lease lease
       :snapshot snapshot :registration registration
       :generation (snapshot-registration-lifecycle-generation registration)))))

(defun close-index-only-visibility (visibility)
  "Release the borrowed VM page and invalidate this proof. The caller owns
and releases the index lease separately."
  (when visibility
    (sb-sys:without-interrupts
      (buf-release-page (index-only-visibility-handle visibility))
      (setf (index-only-visibility-lease visibility) nil
            (index-only-visibility-map-block visibility) nil))))

(defun index-only-visibility-current-p (visibility)
  "Neither a replacement lease nor a reused registration can validate
an old TID. Ordinary admission keeps both relations alive."
  (declare (type index-only-visibility visibility))
  (with-slots (lease table index heap-node index-node heap-generation incarnation
               registration generation snapshot) visibility
    (and lease (btree-read-lease-active-p lease)
         (eq (btree-read-lease-thread lease) sb-thread:*current-thread*)
         (snapshot-registration-active-p registration)
         (eql generation (snapshot-registration-lifecycle-generation registration))
         (eq snapshot (snapshot-registration-snapshot registration))
         (eq snapshot *current-snapshot*)
         (eq incarnation *wal-storage-incarnation*)
         (eql heap-node (pg-class-relfilenode table))
         (eql heap-generation (pg-class-heap-generation table))
         (eql index-node (pg-index-relfilenode index))
         (index-only-storage-eligible-p heap-node index-node))))

(defstruct index-only-stats
  (heap-fetches 0) (heap-reads 0) (vm-reads 0) (returns 0))

(defun index-only-page-visible-p (visibility block &optional stats)
  "Read one VM image under the same lease as the index entry. Inserts
publish the heap and VM clear before publishing the TID. The lease
excludes new index entries and VACUUM removal. A subsequent DELETE
cannot hide a row from this registered snapshot. A lease change always
requires heap visibility checks on any TIDs left from this descent."
  (declare (type (or null index-only-visibility) visibility)
           (type (unsigned-byte 32) block)
           (inline visibilitymap-location))
  (when (and visibility (index-only-visibility-current-p visibility))
    (with-slots (heap-node handle map-block) visibility
      (multiple-value-bind (number byte shift) (visibilitymap-location block)
        (unless (eql number map-block)
          (setf map-block nil)
          (buf-release-page handle)
          (when stats (incf (index-only-stats-vm-reads stats)))
          (buf-acquire-read-page handle heap-node number :visibility)
          (setf map-block number))
        (let ((page (buf-page-handle-page handle)))
          (declare (type (or null (simple-array (unsigned-byte 8) (*))) page))
          (and page (logbitp shift (aref page byte))))))))

(defun index-only-current-row (visibility cursor layout block stats &optional destination)
  "Use the same descent for the TID and the leaf image. A sealed spool
or a buffered TID reader has no such proof and must use the heap."
  (cond ((and visibility cursor (index-only-page-visible-p visibility block stats))
         (when stats (incf (index-only-stats-returns stats)))
         (btree-scan-current-values cursor layout destination))
        (stats (incf (index-only-stats-heap-fetches stats)) nil)))
