;;;; B-tree VACUUM and redo for whole-item removals.
(in-package #:pg)

(defconstant +btree-vacuum-max-split-retries+ 2)

(declaim (inline btree-vacuum-encoded-tid))

(defun btree-vacuum-encoded-tid (page start)
  "Read the singleton TID from a validated item. A return image can
follow the TID, so locate it from the end of the key."
  (btree-read-packed-tid page (+ start 2 (logand (page-u16 page start) +btree-leaf-key-length-mask+))))

(defstruct btree-vacuum-tid-blocks
  (table (make-hash-table :test #'eql) :read-only t)
  block
  offsets)

(defconstant +btree-vacuum-offset-limit+ (1+ (floor +blcksz+ 4)))

(defconstant +btree-vacuum-inline-offset-width+
  (integer-length +btree-vacuum-offset-limit+))

(declaim (inline btree-vacuum-inline-offset-p))

(defun btree-vacuum-inline-offset-p (entry offset)
  (let ((encoded (1+ offset))
        (width +btree-vacuum-inline-offset-width+))
    (or (= encoded (ldb (byte width 0) entry))
        (= encoded (ldb (byte width width) entry))
        (= encoded (ldb (byte width (* 2 width)) entry)))))

(defun btree-vacuum-tid-bitmap-capacity (offset)
  (min +btree-vacuum-offset-limit+ (ash 1 (max 6 (integer-length offset)))))

(defun btree-vacuum-add-block-offset (entry offset)
  (let ((width +btree-vacuum-inline-offset-width+))
    (cond
      ((typep entry 'simple-bit-vector)
       (when (>= offset (length entry))
         (let ((grown (make-array (btree-vacuum-tid-bitmap-capacity offset)
                                  :element-type 'bit :initial-element 0)))
           (replace grown entry)
           (setf entry grown)))
       (setf (sbit entry offset) 1)
       entry)
      ((not entry)
       (1+ offset))
      ((btree-vacuum-inline-offset-p entry offset) entry)
      ((< entry (ash 1 (* 2 width)))
       (logior (ash entry width) (1+ offset)))
      (t
       (let* ((highest (loop for index below 3
                             maximize (1- (ldb (byte width (* index width)) entry)) into prior
                             finally (return (max prior offset))))
              (bits (make-array (btree-vacuum-tid-bitmap-capacity highest)
                                :element-type 'bit :initial-element 0)))
         (dotimes (index 3)
           (setf (sbit bits (1- (ldb (byte width (* index width)) entry))) 1))
         (setf (sbit bits offset) 1)
         bits)))))

(defun map-btree-vacuum-block-offsets (function entry)
  "Visit the offsets of one indexed vacuum block.
Bitmap entries are visited in ascending order. Inline entry order is unspecified."
  (declare (dynamic-extent function))
  (if (typep entry 'simple-bit-vector)
      (loop for start = 1 then (1+ offset)
            for offset = (position 1 entry :start start)
            while offset
            do (funcall function offset))
      (loop with width = +btree-vacuum-inline-offset-width+
            for packed = (or entry 0) then (ash packed (- width))
            while (plusp packed)
            do (funcall function (1- (ldb (byte width 0) packed)))))
  (values))

(defun make-flat-btree-vacuum-dead-tids (tids)
  "Retain exact encoded keys if offsets do not fit the heap block representation."
  (let ((dead (make-hash-table :test #'eql :size (length tids))))
    (loop for (block . offset) in tids
          do (setf (gethash (btree-tid-key block offset) dead) t))
    dead))

(defun make-btree-vacuum-dead-tids (tids)
  "Group heap offsets by block for the index scan's membership probes."
  (let* ((store (make-btree-vacuum-tid-blocks))
         (table (btree-vacuum-tid-blocks-table store)))
    (loop for (block . offset) in tids
          do (unless (< 0 offset +btree-vacuum-offset-limit+)
               (return-from make-btree-vacuum-dead-tids
                 (make-flat-btree-vacuum-dead-tids tids)))
             (setf (gethash block table)
                   (btree-vacuum-add-block-offset (gethash block table) offset)))
    store))

(declaim (inline btree-vacuum-dead-tid-p))

(defun btree-vacuum-dead-tid-p (dead key)
  (if (hash-table-p dead)
      (gethash key dead)
      (let ((block (ash key -16))
            (offset (ldb (byte 16 0) key)))
        (unless (eql block (btree-vacuum-tid-blocks-block dead))
          (setf (btree-vacuum-tid-blocks-block dead) block
                (btree-vacuum-tid-blocks-offsets dead)
                (gethash block (btree-vacuum-tid-blocks-table dead))))
        (let ((entry (btree-vacuum-tid-blocks-offsets dead)))
          (when (and entry (< offset +btree-vacuum-offset-limit+))
            (if (typep entry 'simple-bit-vector)
                (and (< offset (length entry)) (= (sbit entry offset) 1))
                (btree-vacuum-inline-offset-p entry offset)))))))

(defun btree-vacuum-leaf-action (page dead)
  "Validate every leaf item and return :COPY for a deletion, plus whether
the TIDs need the general layout decoder during survivor copying."
  (flet ((scan (page standard-page-p)
           (declare (optimize (speed 3)) (inline page-u16))
           (let ((upper (when standard-page-p (page-upper page)))
                 (limit (length page))
                 (delete-p nil)
                 (postings-p nil))
             (do-live-page-items (page slot start size t)
               (locally (declare (type (unsigned-byte 15) start size))
                 (cond
                   ;; Within an 8 KiB page, this exact length proves both flags
                   ;; clear and leaves six bytes for a single TID.
                   ((and standard-page-p (>= size 8) (<= upper start)
                         (<= (+ start size) limit)
                         (= (page-u16 page start) (- size 8)))
                    (when (and dead (not delete-p))
                      (setf delete-p (btree-vacuum-dead-tid-p
                                      dead (btree-read-packed-tid page (- (+ start size) 6))))))
                   (t
                    (multiple-value-bind (field count key-end) (btree-leaf-item-shape page start size)
                      (when (> count 1)
                        (setf postings-p t))
                      (when (logbitp 15 field)
                        (map-btree-key-segments
                         page (+ start 2) key-end
                         (lambda (flag payload next raw)
                           (when (= flag 1)
                             (pglz-validate page raw :start payload :end next)))))
                      (when (and dead (not delete-p))
                        (setf delete-p
                              (loop repeat count for position from key-end by 6
                                      thereis (btree-vacuum-dead-tid-p
                                               dead (btree-read-packed-tid page position))))))))))
             (values (when delete-p :copy) postings-p))))
    (declare (inline scan))
    (if (and (typep page '(simple-array (unsigned-byte 8) (*))) (= (length page) +blcksz+))
        (scan page t)
        (scan page nil))))

(defun btree-vacuum-copy-leaf-survivors (page replacement dead actions from to)
  "Pack the same validated items on the primary and during redo.
With DEAD, record the offsets of removed entries in ACTIONS if supplied.
Without DEAD, consume the validated WAL offsets in [FROM, TO)."
  (let ((pos from))
    (declare (type fixnum pos))
    (flet ((copy-survivors (source destination)
             (let ((lower (page-lower destination))
                   (upper (page-upper destination))
                   (destination-slot 0))
               (declare (type fixnum lower upper destination-slot)
                        (inline maxalign page-u16 page-u32 page-set-lp page-set-u32))
               (do-live-page-items (source slot start size t)
                 (locally (declare (type (unsigned-byte 15) start size))
                   (cond ((if dead
                              (btree-vacuum-dead-tid-p dead (btree-vacuum-encoded-tid source start))
                              (and (< pos to) (= slot (page-u16 actions pos))))
                          (setf pos (if (and dead actions)
                                        (wal-set-vacuum-action actions pos slot 0)
                                        (+ pos 2))))
                         (t
                          (incf lower +size-of-item-id+)
                          (setf upper (or (copy-normal-page-item source destination (incf destination-slot)
                                                                 start size upper lower)
                                          (ereport "XX000" "could not rebuild B-tree leaf page")))))))
               (setf (page-lower destination) lower
                     (page-upper destination) upper))))
      (declare (inline copy-survivors))
      (if (and (typep page '(simple-array (unsigned-byte 8) (*)))
               (typep replacement '(simple-array (unsigned-byte 8) (*))))
          (locally (declare (optimize (speed 3))) (copy-survivors page replacement))
          (copy-survivors page replacement)))
    (when (and (not dead) (/= pos to))
      (error "vacuum WAL refers to a missing B-tree item"))
    (values replacement pos)))

(defun btree-vacuum-posting-survivor-item (page start size dead positions)
  "Return the surviving item's source span, or NIL if all its TIDs died."
  (declare (type (simple-array (unsigned-byte 16) (*)) positions))
  (flet ((pack-survivors (page)
           (multiple-value-bind (field count key-end) (btree-leaf-item-shape page start size)
             (let ((kept 0))
               (loop repeat count for position from key-end by 6
                     unless (btree-vacuum-dead-tid-p dead (btree-read-packed-tid page position))
                       do (setf (aref positions kept) position)
                          (incf kept))
               (cond ((zerop kept) nil)
                     ((= kept count) (values page start (+ start size)))
                     (t
                      (let* ((key-size (- key-end start))
                             (item (make-array (+ key-size (* 6 kept)) :element-type '(unsigned-byte 8))))
                        (replace item page :start2 start :end2 key-end)
                        (when (= kept 1)
                          (page-set-u16 item 0 field))
                        (dotimes (i kept)
                          (let ((position (aref positions i)))
                            (replace item page :start1 (+ key-size (* 6 i))
                                               :start2 position :end2 (+ position 6))))
                        (values item 0 (length item)))))))))
    (declare (inline pack-survivors))
    ;; Let the compiler specialize reads and copies from simple byte vectors.
    (if (typep page '(simple-array (unsigned-byte 8) (*)))
        (locally (declare (type (simple-array (unsigned-byte 8) (*)) page))
          (pack-survivors page))
        (pack-survivors page))))

(defun btree-vacuum-copy-leaf-with-postings (page dead)
  "Repack a validated leaf, shortening or removing postings with dead TIDs."
  (let ((replacement (btree-new-page nil))
        (positions (make-array +btree-max-posting-tids+ :element-type '(unsigned-byte 16))))
    (declare (dynamic-extent positions))
    (do-live-page-items (page slot start size t)
      (multiple-value-bind (item from to)
          (btree-vacuum-posting-survivor-item page start size dead positions)
        (when (and item (not (page-add-item replacement item :start from :end to :allow-reuse nil)))
          (ereport "XX000" "could not rebuild B-tree leaf page"))))
    replacement))

(defun btree-vacuum-replay-leaf (page destination actions start end)
  "Replay deletions of entire B-tree items, never a partial posting."
  (unless (and (typep page '(simple-array (unsigned-byte 8) (#.+blcksz+)))
               (typep destination '(simple-array (unsigned-byte 8) (#.+blcksz+)))
               (not (or (eq page destination) (eq actions destination)))
               (= (btree-page-type page) +btree-page-leaf+)
               (btree-page-layout-p page)
               (not (nth-value 1 (btree-vacuum-leaf-action page nil))))
    (error "invalid B-tree leaf for vacuum WAL"))
  (wal-map-vacuum-actions actions start end (page-lp-count page) nil t)
  (page-init destination)
  (set-btree-page-type destination +btree-page-leaf+)
  (btree-vacuum-copy-leaf-survivors page destination nil actions start end))

(defun btree-vacuum-rebuild-leaf (page dead &optional actions)
  "Build a replacement only when a validated leaf contains an entry to remove."
  (multiple-value-bind (action postings-p) (btree-vacuum-leaf-action page dead)
    (when action
      (if postings-p
          (values (btree-vacuum-copy-leaf-with-postings page dead) nil)
          (btree-vacuum-copy-leaf-survivors page (btree-new-page nil) dead actions 0 nil)))))

(defvar *btree-vacuum-deletions* nil
  "Reusable deletion offsets for a scan that can log complete leaf-item removals.")

(defun btree-vacuum-stage-page (node block replacement btree-p &optional source used)
  "Stage the replacement under the caller's index gate. Only the B-tree
packing paths certify an empty gap. SOURCE is a borrowed, stamped leaf."
  (with-wal-page-batch
    (buf-write node block replacement :main :recycle nil
               (if (and btree-p *wal-certified-page-gaps-p*)
                   (- (page-upper replacement) (page-lower replacement))
                   0))
    (when source
      (vacuum-note-leaf-deletions node block source *btree-vacuum-deletions* used))
    (btree-record-mutation node))
  t)

(defun btree-vacuum-delete-page-tids (relfilenode block dead handle scratch rebuild)
  (let ((replacement
          (with-buf-read-page (page relfilenode block :main scratch handle)
            (cond (rebuild (funcall rebuild block page dead))
                  ((and page (= (btree-page-type page) +btree-page-leaf+))
                   (multiple-value-bind (next used)
                       (btree-vacuum-rebuild-leaf page dead *btree-vacuum-deletions*)
                     (when (and *btree-vacuum-deletions* used (plusp (page-u64 page +pd-lsn-off+)))
                       (return-from btree-vacuum-delete-page-tids
                         (btree-vacuum-stage-page relfilenode block next t page used)))
                     next))))))
    ;; Release a dirty predecessor before replacing it so that it can
    ;; return to the writer's pool. Unstamped pages cannot authorize redo.
    (when replacement
      (btree-vacuum-stage-page relfilenode block replacement (not rebuild)))))

(defun btree-vacuum-scan-tids (relfilenode dead nblocks
                               &key exclusive after-page-function stop-requested-p maintenance-write-interval rebuild)
  (let* ((handle (make-buf-page-handle))
         (scratch (make-page))
         (*smgr-read-window* (when (>= nblocks 4) (make-smgr-read-window scratch nblocks)))
         (writes 0)
         (writes-until-maintenance maintenance-write-interval))
    (dotimes (block nblocks writes)
      (when (and stop-requested-p (funcall stop-requested-p))
        (return-from btree-vacuum-scan-tids :stopped))
      (check-for-interrupts)
      (let ((result (flet ((prune ()
                             (btree-vacuum-delete-page-tids relfilenode block dead handle scratch rebuild)))
                      (if exclusive
                          (prune)
                          (with-btree-relation-lock (relfilenode :stop-requested-p stop-requested-p)
                            (prune))))))
        (cond ((eq result :stopped) (return-from btree-vacuum-scan-tids :stopped))
              (result
               (incf writes)
               (when (and writes-until-maintenance
                          (zerop (decf writes-until-maintenance)))
                 (wal-commit-maintenance)
                 (setf writes-until-maintenance maintenance-write-interval)))))
      ;; Tests use this hook to force splits between page visits. The final pass
      ;; deliberately omits it while holding the split barrier.
      (when (and after-page-function (not exclusive))
        (funcall after-page-function relfilenode block)))))

(defun btree-vacuum-delete-from-store (relfilenode dead &key after-page-function stop-requested-p maintenance-write-interval rebuild)
  "Remove index entries in DEAD, retrying before a write-locked final scan.
Commit accepted index edits before returning, including on cooperative stop.
A heap batch can reuse the same store for sequential index scans.
MAINTENANCE-WRITE-INTERVAL allows incremental publication between page locks
during the retryable scan. The final pass keeps its relation lock until commit.
REBUILD supplies another TID method's (block, borrowed page, dead) callback."
  (when dead
    (let* ((retries 0)
           (*vacuum-redo-candidates*
             (when (and *wal-ready* (not rebuild)
                        (with-wal-page-state-lock (wal-current-claim-directory)))
               (make-hash-table :test #'eql)))
           (*wal-maintenance-redo-candidate-function* (vacuum-make-redo-candidate-function relfilenode))
           (*btree-vacuum-deletions* (when *vacuum-redo-candidates*
                                       (make-array +vacuum-redo-action-buffer-size+
                                                   :element-type '(unsigned-byte 8)))))
      (flet ((scan-and-commit (exclusive)
               (let ((outcome (btree-vacuum-scan-tids
                               relfilenode dead (buf-nblocks relfilenode)
                               :exclusive exclusive :rebuild rebuild :after-page-function after-page-function
                               :stop-requested-p stop-requested-p
                               :maintenance-write-interval
                               (unless exclusive maintenance-write-interval))))
                 (wal-commit-maintenance)
                 (when *vacuum-redo-candidates* (clrhash *vacuum-redo-candidates*))
                 (when (eq outcome :stopped)
                   (return-from btree-vacuum-delete-from-store :stopped))
                 outcome)))
        (loop for generation = (btree-split-generation relfilenode)
              ;; Every leaf write is counted here and bumps the generation.
              ;; Any additional advance means another writer changed the index.
              do (let ((writes (scan-and-commit nil)))
                   (when (= (+ generation writes) (btree-split-generation relfilenode))
                     (return)))
                 (if (< retries +btree-vacuum-max-split-retries+)
                     (incf retries)
                     (progn
                       ;; Stabilize the page set without blocking unrelated indexes.
                       (when (eq :stopped
                                 (with-btree-relation-lock (relfilenode :stop-requested-p stop-requested-p)
                                   (scan-and-commit t)))
                         (return-from btree-vacuum-delete-from-store :stopped))
                       (return)))))))
  (values))

(defun btree-vacuum-delete-tids (relfilenode tids &key after-page-function stop-requested-p)
  (when tids
    (btree-vacuum-delete-from-store relfilenode (make-btree-vacuum-dead-tids tids)
                                    :after-page-function after-page-function
                                    :stop-requested-p stop-requested-p)))
