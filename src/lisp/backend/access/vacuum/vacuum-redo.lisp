;;;; Scan-local WAL edit receipts for lazy VACUUM.
(in-package #:pg)

(defconstant +vacuum-max-pages-per-batch+ 8192)

(defun vacuum-page-address (batch-start start end)
  (list batch-start start end *wal-storage-incarnation*
        *wal-insert-timeline* *wal-segment-namespace*))

(defvar *vacuum-redo-candidates* nil
  "Scan-local dirty references paired with their compact edits and predecessors.")

(defconstant +vacuum-redo-action-buffer-size+
  (* 2 (floor (- +blcksz+ +size-of-page-header+) +size-of-item-id+))
  "Maximum bytes for one two-byte action per line pointer.")

(defvar *vacuum-packed-receipts* nil
  "Pruned heap pages that can be reaped against the same full image.")

(defun vacuum-page-address-current-p (address)
  (when address
    (destructuring-bind (batch-start start end incarnation timeline namespace) address
      (declare (ignore start))
      (and (eq incarnation *wal-storage-incarnation*)
           (eql timeline *wal-insert-timeline*)
           (eq namespace *wal-segment-namespace*)
           (<= *wal-checkpoint-lsn* batch-start)
           (<= end *wal-durable-lsn*)))))

(defun vacuum-qualified-redo-candidate (block current-reference)
  (let ((edit (gethash block *vacuum-redo-candidates*)))
    (when edit (remhash block *vacuum-redo-candidates*))
    (when (and edit current-reference
               (eq current-reference (sb-ext:weak-pointer-value (wal-vacuum-edit-reference edit)))
               (vacuum-page-address-current-p (wal-vacuum-edit-address edit)))
      (when (wal-vacuum-edit-retain-for-reap-p edit)
        (when (>= (hash-table-count *vacuum-packed-receipts*) +vacuum-max-pages-per-batch+)
          (clrhash *vacuum-packed-receipts*))
        (setf (gethash block *vacuum-packed-receipts*) edit))
      edit)))

(defun vacuum-make-redo-candidate-function (relfilenode)
  "Limit the active vacuum's compact redo candidates to one relation."
  (when *vacuum-redo-candidates*
    (lambda (node block reference)
      (when (= node relfilenode)
        (vacuum-qualified-redo-candidate block reference)))))

(defun vacuum-note-redo-candidate (node block address redo &optional retain-p)
  "Associate REDO with exactly the version just staged in this page batch.
Falling back to a full image is safe if a retry or a competing publication
overtakes this scan. Bound the table even when these entries go unclaimed."
  (when *vacuum-redo-candidates*
    (cond (redo
           (when (>= (hash-table-count *vacuum-redo-candidates*) +vacuum-max-pages-per-batch+)
             (clrhash *vacuum-redo-candidates*))
           (let* ((key (wal-page-key node block))
                  (reference (gethash key *wal-page-batch*)))
             (setf (gethash block *vacuum-redo-candidates*)
                   (make-wal-vacuum-edit :key key :address address :redo redo
                                         :reference (sb-ext:make-weak-pointer reference)
                                         :retain-for-reap-p retain-p))))
          (t (remhash block *vacuum-redo-candidates*)))))

(defun vacuum-anchored-redo (anchor crc mode actions used &optional retain-p)
  "Frame an edit from the retained full image and the used prefix of ACTIONS."
  (when anchor
    (let ((batch (wal-claim-anchor-batch anchor))
          (start (wal-claim-anchor-start anchor))
          (end (wal-claim-anchor-end anchor)))
      (values (vacuum-page-address batch start end)
              (wal-make-vacuum-redo batch start end crc mode actions used)
              retain-p))))

(defun vacuum-note-leaf-deletions (node block source actions used)
  "Consult the directory under the WAL lock before hashing the borrowed leaf.
An older checkpoint or a previous compact edit cannot supply a full image."
  (let ((directory (wal-current-claim-directory)))
    (when directory
      (multiple-value-bind (anchor crc)
          (wal-full-image-identity (wal-claim-directory-records directory)
                                   node block (page-u64 source +pd-lsn-off+))
        (when (and anchor (= crc (wal-crc32 source)))
          (multiple-value-bind (address redo)
              (vacuum-anchored-redo anchor crc :leaf actions used)
            (vacuum-note-redo-candidate node block address redo)))))))
