;;;; Equality probes, rescans and lease-scoped B-tree cursor state.

(in-package #:pg)

(defstruct btree-equal-cursor
  "TIDS holds NIL, one packed TID or a private buffer of matching leaf TIDs.
After the leaf, visit the pending BLOCK at LEVEL before the children in STACK."
  relfilenode key block level stack tids lease)

(defstruct btree-equal-cursor-frame
  "Child level and the ordered blocks still to visit at that level."
  level entries (next 0))

(defstruct btree-rescan
  "Private root image and leaf prediction for equality probes. LEAF may
be pinned by the lease. Only SCRATCH can receive copies. Duplicate
traversal state remains local to each cursor."
  root level plain-branch-count leaf scratch block candidate
  (last-slot 0 :type fixnum) (step 1 :type fixnum))

(defun btree-hinted-leaf-bound (page count logical cache)
  "Try the previous slot displacement on a stable leaf image. As in _bt_binsrch,
the result must be the first equal slot. Verify the predecessor even when
the prediction hits, since duplicates can occupy several posting lists."
  (let* ((last (btree-rescan-last-slot cache))
         (slot (+ last (btree-rescan-step cache))))
    (when (and (plusp last) (<= 1 slot count))
      (multiple-value-bind (order position n)
          (btree-compare-page-key page slot logical 6 count)
        (when (and (eql order 0)
                   (or (= slot 1)
                       (eql 1 (btree-compare-page-key page (1- slot) logical 6 count))))
          (setf (btree-rescan-last-slot cache) slot)
          (return-from btree-hinted-leaf-bound (values slot position nil n)))))
    (multiple-value-bind (first position previous n)
        (btree-page-key-lower-bound page count logical 1 (1+ count) 6)
      (setf (btree-rescan-step cache) (if (and position (plusp last)) (- first last) 1)
            (btree-rescan-last-slot cache) (if position first 0))
      (values first position previous n))))

(defun btree-equal-page-some-span (page logical visit &optional cache)
  "Visit the matching runs of six-byte TIDs in leaf order, stopping on success."
  (let ((count (page-lp-count page)))
    (multiple-value-bind (first offset previous tid-count)
        (if cache
            (btree-hinted-leaf-bound page count logical cache)
            (btree-page-key-lower-bound page count logical 1 (1+ count) 6))
      (declare (ignore previous))
      (when first
        (unless offset (return-from btree-equal-page-some-span nil))
        (when (funcall visit offset tid-count) (return-from btree-equal-page-some-span t)))
      ;; A hole during binary search requires a scan from the beginning.
      (loop for slot from (if first (1+ first) 1) to count
            do (multiple-value-bind (order position n)
                   (btree-compare-page-key page slot logical 6 count)
                 (when order
                   (when (minusp order) (return nil))
                   (when (and (zerop order) (funcall visit position n)) (return t))))))))

(defun btree-equal-page-some-tid (page logical predicate)
  "Test matching leaf TIDs in order, stopping at the first successful call."
  (flet ((visit (offset tid-count)
           (loop repeat tid-count for position from offset by 6
                   thereis (funcall predicate (page-u32 page position)
                                    (page-u16 page (+ position 4))))))
    (declare (dynamic-extent #'visit))
    (btree-equal-page-some-span page logical #'visit)))

(defstruct btree-equal-batch
  "Private matching TID bytes for one leaf. No reference to a borrowed page survives."
  (bytes #() :type vector)
  (next 0 :type fixnum)
  (end 0 :type fixnum))

(defun btree-append-equal-span (tids page offset count)
  "Keep a singleton in a register-sized integer. On a second match or
posting, copy contiguous TID bytes without building a list per leaf.
Valid spans occupy at most a page, even across several equal slots."
  (when (and (null tids) (= count 1))
    (return-from btree-append-equal-span
      (btree-tid-key (page-u32 page offset) (page-u16 page (+ offset 4)))))
  (let ((batch (if (btree-equal-batch-p tids) tids (make-btree-equal-batch))))
    (with-slots (bytes end) batch
      (let* ((start (if (integerp tids) 6 end))
             (size (* 6 count))
             (needed (+ start size)))
        (when (> needed +blcksz+) (ereport "XX001" "invalid index leaf posting size"))
        (when (> needed (length bytes))
          (setf bytes (replace (make-array (min +blcksz+ (max needed (* 2 (length bytes))))
                                           :element-type '(unsigned-byte 8))
                               bytes :end2 end)))
        (when (integerp tids) (btree-write-packed-tid bytes 0 tids))
        (replace bytes page :start1 start :start2 offset :end2 (+ offset size))
        (setf end needed)))
    batch))

(defun btree-load-equal-leaf (cursor page &optional cache)
  "Replace the consumed leaf's matches, reusing any private duplicate buffer."
  (with-slots (tids key) cursor
    (if (btree-equal-batch-p tids)
        (setf (btree-equal-batch-next tids) 0 (btree-equal-batch-end tids) 0)
        (setf tids nil))
    (flet ((collect-span (offset count)
             (setf tids (btree-append-equal-span tids page offset count))
             nil))
      (declare (dynamic-extent #'collect-span))
      (btree-equal-page-some-span page (btree-logical-key key) #'collect-span cache))))

(defun btree-equal-cursor-visit (cursor level page &optional plain-branch-count)
  (let ((key (btree-equal-cursor-key cursor)))
    (if (zerop level)
        (btree-load-equal-leaf cursor page)
        (let ((children (or (and plain-branch-count
                                 (btree-plain-branch-block page key plain-branch-count))
                            (btree-equal-page-children page key))))
          (cond ((integerp children)
                 (setf (btree-equal-cursor-block cursor) children
                       (btree-equal-cursor-level cursor) (1- level)))
                ((plusp (length children))
                 (push (make-btree-equal-cursor-frame
                        :level (1- level) :entries children)
                       (btree-equal-cursor-stack cursor))))))))

(defconstant +btree-rescan-leaf-pins+ 32)

(defstruct (btree-rescan-pin (:include buf-page-handle))
  block plain-count)

(defconstant +btree-rescan-branch-pins+ 4)

(defconstant +btree-rescan-index-pins+ (+ +btree-rescan-leaf-pins+ +btree-rescan-branch-pins+))

(defun btree-note-rescan-leaf (cache block page pinned-p)
  "Predict slots after consecutive misses on one leaf. A lease pin is
already stable. For short reads copy into private scratch before release."
  (when (eql block (shiftf (btree-rescan-candidate cache) block))
    (with-slots (leaf scratch (cached-block block)) cache
      ;; Invalidate before changing scratch, including across cancellation.
      (setf cached-block nil
            (btree-rescan-last-slot cache) 0
            (btree-rescan-step cache) 1
            leaf (if pinned-p page
                     (setf scratch (if scratch (replace scratch page) (copy-seq page))))
            cached-block block))))

(defun btree-visit-rescan-page (cursor lease level block)
  "Return true after visiting a page under a read lease. A branch
below the root and its leaves compete for a single-page buffer reader.
Keep branches separate so leaves never displace their parents. Conflicts
use ordinary short reads instead of repeatedly certifying new branches.
The lease owns every handle before acquisition, including on cancellation."
  (let* ((node (btree-equal-cursor-relfilenode cursor))
         (pins (or (btree-read-lease-pins lease)
                   (setf (btree-read-lease-pins lease)
                         (make-array +btree-rescan-index-pins+
                                     :initial-element nil))))
         (slot (if (zerop level)
                   (mod block +btree-rescan-leaf-pins+)
                   (+ +btree-rescan-leaf-pins+ (mod block +btree-rescan-branch-pins+))))
         (pin (svref pins slot)))
    (flet ((visit (page)
             (when (zerop level)
               (btree-note-rescan-leaf (btree-read-lease-rescan lease) block page (btree-rescan-pin-block pin)))
             (btree-equal-cursor-visit cursor level page (btree-rescan-pin-plain-count pin))
             t))
      (cond
        ((null pin)
         ;; One admission attempt per slot. A NIL block after the attempt
         ;; keeps pressure or spill reads on the short-read path.
         (setf pin (make-btree-rescan-pin) (svref pins slot) pin)
         (unwind-protect
              (let ((page (buf-acquire-read-page pin node block)))
                (unless page (ereport "XX000" "index page ~a is missing" block))
                (when (buf-borrow-retainable-p pin)
                  (setf (btree-rescan-pin-plain-count pin) (and (plusp level) (btree-plain-branch-count page))
                        (btree-rescan-pin-block pin) block))
                (visit page))
           (unless (btree-rescan-pin-block pin) (buf-release-page pin))))
        ((eql block (btree-rescan-pin-block pin))
         (visit (buf-page-handle-page pin)))))))

(defvar *session-index-branches* nil)

(defstruct btree-branch-cache
  state token generation incarnation streams pgdata checksum
  level root count branches terminal-status)

(defun btree-branch-read-state (node)
  "Only a shared reader can reuse immutable routing pages between probes."
  (let* ((lease (first *btree-read-leases*))
         (state (and lease (btree-read-lease-lock-state lease))))
    (and state (eql node (btree-relation-lock-state-node state))
         (eq sb-thread:*current-thread* (btree-read-lease-thread lease))
         (btree-read-lease-active-p lease)
         (not (btree-read-lease-writer-reentrant-p lease))
         *wal-ready* (not *wal-poisoned*) (not *wal-page-batch*)
         (not *wal-pending-page-publication*) (not *wal-pending-page-publication-tail*)
         (not (recovery-in-progress-p))
         (not (smgr-deferred-relation-owner node :main))
         (not (current-relation-replacement node :main))
         state)))

(defun btree-branch-cache-current-p (cache node)
  (and (btree-branch-cache-p cache)
       (eq (btree-branch-cache-state cache) (btree-branch-read-state node))
       (eq *wal-page-cache* (car *wal-clean-read-token*))
       (eq (cdr *wal-clean-read-token*) (btree-branch-cache-token cache))
       (eql *smgr-page-generation* (btree-branch-cache-generation cache))
       (eq *wal-storage-incarnation* (btree-branch-cache-incarnation cache))
       (eq *relation-streams* (btree-branch-cache-streams cache))
       (equal *pgdata* (btree-branch-cache-pgdata cache))
       (eql (getf *wal-control-metadata* :page-checksum-version)
            (btree-branch-cache-checksum cache))))

(defun btree-new-branch-cache (node)
  "Issue a clean token under WAL exclusion. A split generation alone cannot
account for private batches, rollback or publication after the writer exits."
  (let ((state (btree-branch-read-state node)))
    ;; Alternating reads and writes in a transaction would repeatedly
    ;; pay for copies that the next write promptly invalidates.
    (when (and state *backend* (or (not (backend-explicit *backend*))
                                   (backend-transaction-read-only-p)))
      (with-wal-page-state-lock
        (when (wal-clean-token-under-lock)
          (make-btree-branch-cache
           :state state :token (cdr *wal-clean-read-token*)
           :generation *smgr-page-generation* :incarnation *wal-storage-incarnation*
           :checksum (getf *wal-control-metadata* :page-checksum-version)
           :streams *relation-streams* :pgdata *pgdata*))))))

(defun btree-visit-cached-branch (cursor level block node)
  (let ((cache *session-index-branches*))
    (when (and (btree-branch-cache-current-p cache node)
               (btree-branch-cache-branches cache))
      (let* ((slots (btree-branch-cache-branches cache))
             (slot (mod block (length slots)))
             (entry (svref slots slot)))
        (cond ((eql (first entry) block)
               (charge-statement-resource statement-resource-usage-clean-cache-hits))
              (entry (return-from btree-visit-cached-branch nil))
              (t
               (with-buf-read-page (page node block)
                 (unless page (ereport "XX000" "index page ~a is missing" block))
                 (setf entry (list block (copy-seq page) (btree-plain-branch-count page))
                       (svref slots slot) entry))))
        (btree-equal-cursor-visit cursor level (second entry) (third entry))
        t))))

(defun btree-equal-cursor-load-node (cursor level block)
  "Use the predicted leaf first, then lease pins for deep trees or scattered probes."
  (let* ((lease (btree-equal-cursor-lease cursor))
         (rescan (and lease (btree-read-lease-rescan lease)))
         (cache (and (zerop level) rescan))
         (node (btree-equal-cursor-relfilenode cursor)))
    (cond
      ((and (plusp level) (not lease) *session-index-branches*
            (btree-visit-cached-branch cursor level block node)))
      ((and cache (eql block (btree-rescan-block cache)))
       (btree-load-equal-leaf cursor (btree-rescan-leaf cache) cache))
      ((and rescan
            (or (> (btree-rescan-level rescan) 1)
                (btree-read-lease-pins lease)
                ;; A second leaf arrived before the first became the cached prediction.
                (let ((last (btree-rescan-candidate rescan)))
                  (and last (not (eql last block)) (not (eql last (btree-rescan-block rescan))))))
            (btree-visit-rescan-page cursor lease level block)))
      (t
       (with-buf-read-page (page node block)
         (unless page (ereport "XX000" "index page ~a is missing" block))
         (when cache (btree-note-rescan-leaf cache block page nil))
         (btree-equal-cursor-visit cursor level page))))))

(defun check-btree-rescan-lease (node lease)
  (unless (and (btree-read-lease-active-p lease)
               (eql node (btree-relation-lock-state-node (btree-read-lease-lock-state lease)))
               (eq (btree-read-lease-thread lease) sb-thread:*current-thread*))
    (error "B-tree rescan requires an active local lease for relation ~a" node)))

(defun btree-cursor-next-tid (cursor &optional tid-scratch)
  "Return a fresh pair or fill TID-SCRATCH, which the caller must consume before reuse."
  (let ((lease (btree-equal-cursor-lease cursor)))
    (when lease (check-btree-rescan-lease (btree-equal-cursor-relfilenode cursor) lease)))
  (loop
    (let ((tids (btree-equal-cursor-tids cursor)))
      (cond ((btree-equal-batch-p tids)
             (with-slots (bytes next end) tids
               (when (< next end)
                 (return (btree-read-scan-tid bytes (prog1 next (incf next 6)) tid-scratch)))))
            (tids
             (setf (btree-equal-cursor-tids cursor) nil)
             (return (btree-scan-tid-pair (ash tids -16) (ldb (byte 16 0) tids) tid-scratch)))))
    (let ((block (shiftf (btree-equal-cursor-block cursor) nil)))
      (cond (block
                (btree-equal-cursor-load-node cursor (btree-equal-cursor-level cursor) block))
            ((btree-equal-cursor-stack cursor)
             (let* ((frame (first (btree-equal-cursor-stack cursor)))
                    (entries (btree-equal-cursor-frame-entries frame))
                    (child (svref entries (btree-equal-cursor-frame-next frame))))
               (when (= (incf (btree-equal-cursor-frame-next frame)) (length entries))
                 (pop (btree-equal-cursor-stack cursor)))
               (btree-equal-cursor-load-node cursor (btree-equal-cursor-frame-level frame) child)))
            (t (return nil))))))

(defun open-btree-equal-cursor-unlocked (relfilenode key)
  "Start an equality scan under the caller's relation read or write lease."
  (let* ((cursor (make-btree-equal-cursor :relfilenode relfilenode :key key))
         (cache *session-index-branches*))
    (cond
      ((btree-branch-cache-current-p cache relfilenode)
       (charge-statement-resource statement-resource-usage-clean-cache-hits 2)
       (btree-equal-cursor-visit cursor (btree-branch-cache-level cache)
                                 (btree-branch-cache-root cache) (btree-branch-cache-count cache)))
      (t
       (when cache
         (setf *session-index-branches* :cold
               cache (and (eql cache relfilenode) (btree-new-branch-cache relfilenode))))
       (with-btree-root-page (page level block relfilenode)
         (when (and *session-index-branches* (plusp level))
           (setf *session-index-branches* relfilenode))
         (when (and cache (plusp level))
           (setf (btree-branch-cache-branches cache) (and (> level 1) (make-array 32 :initial-element nil))
                 (btree-branch-cache-root cache) (copy-seq page)
                 (btree-branch-cache-level cache) level
                 (btree-branch-cache-count cache) (btree-plain-branch-count page)
                 *session-index-branches* cache))
         (btree-equal-cursor-visit cursor level page))))
    cursor))

(defun clear-btree-equal-cursor (cursor)
  "Discard even unread duplicates and pending downlinks before recycling a private probe."
  (setf (btree-equal-cursor-key cursor) nil
        (btree-equal-cursor-block cursor) nil
        (btree-equal-cursor-level cursor) nil
        (btree-equal-cursor-stack cursor) nil
        (btree-equal-cursor-tids cursor) nil
        (btree-equal-cursor-lease cursor) nil)
  cursor)

(defun btree-predicted-leaf-tids (cache key)
  "Try the predicted interior slot on the leased leaf before descending.
Strict live neighbors prove that the entire equal run fits in one slot,
including its posting list. Leave uncertain entries to ordinary descent."
  (declare (optimize (speed 3)))
  (let* ((last (btree-rescan-last-slot cache))
         (slot (+ last (btree-rescan-step cache)))
         (page (btree-rescan-leaf cache)))
    (when (and (plusp last) (btree-rescan-block cache) page)
      (let ((count (page-lp-count page))
            (logical (btree-logical-key key)))
        (flet ((match (index expected)
                 (declare (inline page-get-lp page-u16 compare-octet-vector-to-span))
                 (with-live-page-item (page index start len count)
                   (multiple-value-bind (field n end) (btree-leaf-item-shape page start len t)
                     (when (and field (not (logbitp 15 field))
                                (= expected (compare-octet-vector-to-span logical page (+ start 2) field)))
                       (values end n))))))
          (declare (inline match))
          (when (and (< 1 slot count)
                     (<= (+ +size-of-page-header+ (* count +size-of-item-id+)) (page-upper page) (length page)))
            (multiple-value-bind (offset n) (match slot 0)
              (when (and offset (match (1- slot) 1) (match (1+ slot) -1))
                (setf (btree-rescan-last-slot cache) slot)
                (btree-append-equal-span nil page offset n)))))))))

(defun open-btree-equal-rescan (node key lease &optional spare)
  "Reuse the root starting with the second probe on a shared index lease.
SPARE must be a cleared, exclusively owned cursor from a closed probe.
One-off lookups need no lease-local copies. Writer leases and private replacement
files can change between probes and must read the current image each time.
Only cursors sharing the rescan images retain a lease reference. The caller
protects ordinary cursors for their full traversal as for any unlocked scan."
  (check-btree-rescan-lease node lease)
  (when (or (btree-read-lease-writer-reentrant-p lease)
            (current-relation-replacement node :main))
    (return-from open-btree-equal-rescan (open-btree-equal-cursor-unlocked node key)))
  (with-slots (rescan) lease
    (unless rescan
      (setf rescan :seen)
      (return-from open-btree-equal-rescan (open-btree-equal-cursor-unlocked node key)))
    (when (eq rescan :seen)
      (multiple-value-bind (root level)
          (with-btree-root-page (page height block node)
            (values (copy-seq page) height))
        (let ((count (and (plusp level) (btree-plain-branch-count root))))
          (setf rescan (make-btree-rescan :root root :level level :plain-branch-count count)))))
    (let ((cursor (or spare (make-btree-equal-cursor))))
      (setf (btree-equal-cursor-relfilenode cursor) node
            (btree-equal-cursor-key cursor) key
            (btree-equal-cursor-lease cursor) lease)
      (let ((tids (btree-predicted-leaf-tids rescan key)))
        (if tids
            (setf (btree-equal-cursor-tids cursor) tids)
            (btree-equal-cursor-visit cursor (btree-rescan-level rescan) (btree-rescan-root rescan)
                                      (btree-rescan-plain-branch-count rescan))))
      cursor)))

(defun clone-btree-equal-cursor (cursor)
  "Copy mutable frame positions and unread TID bytes for detachment.
The original may advance to another leaf and overwrite its buffer."
  (let ((copy (copy-btree-equal-cursor cursor))
        (tids (btree-equal-cursor-tids cursor)))
    (when (btree-equal-batch-p tids)
      (with-slots (bytes next end) tids
        (setf (btree-equal-cursor-tids copy)
              (when (< next end)
                (make-btree-equal-batch :bytes (subseq bytes next end) :end (- end next))))))
    (setf (btree-equal-cursor-stack copy)
          (mapcar #'copy-btree-equal-cursor-frame (btree-equal-cursor-stack cursor)))
    copy))

(defun call-with-btree-equal-cursor (relfilenode key function)
  "Call FUNCTION with an initialized cursor and its scoped read lease."
  (call-with-btree-relation-read-lease
   relfilenode
   (lambda (lease)
     (funcall function (open-btree-equal-cursor-unlocked relfilenode key) lease))))

(defun btree-probe-leaf-scratch (workspace)
  "Allocate a private leaf only on first use, separately from the pinned root."
  (or (btree-probe-leaf workspace)
      (setf (btree-probe-leaf workspace) (make-page))))

(defun call-with-btree-equal-tid-probe-unlocked (relfilenode function)
  "Call FUNCTION with an equality probe under the caller's index lease.
A probe also returns the insertion leaf block when no separator is ambiguous."
  (let ((scratch *btree-equality-probe-pages*))
    (with-btree-root-page (root root-level root-block relfilenode (and scratch (btree-probe-branch scratch)))
      ;; Downlinks are detached block numbers. Release each internal page
      ;; before descending so one spill buffer serves every intermediate level.
      (let ((branch-spill-cache (when (and scratch (> root-level 1))
                                  (make-buf-spill-read-cache :spill-only-p t)))
            ;; A callback may run another probe before either read ends.
            (*btree-equality-probe-pages* nil))
        (flet ((search-key (key predicate read-leaf)
                 (let ((logical (btree-logical-key key)))
                   (labels ((visit-child (level block)
                              (if (zerop level)
                                  (let ((leaf (funcall read-leaf block)))
                                    (unless leaf
                                      (ereport "XX000" "index page ~a is missing" block))
                                    (values (btree-equal-page-some-tid leaf logical predicate) block))
                                  (let ((children
                                          (with-buf-read-page (child relfilenode block :main branch-spill-cache)
                                            (unless child
                                              (ereport "XX000" "index page ~a is missing" block))
                                            (btree-equal-page-children child logical))))
                                    (visit-children children (1- level)))))
                            (visit-children (children level)
                              (if (integerp children)
                                  (visit-child level children)
                                  (loop for block across children
                                          thereis (nth-value 0 (visit-child level block))))))
                     (if (zerop root-level)
                         (values (btree-equal-page-some-tid root logical predicate) root-block)
                         (visit-children (btree-equal-page-children root logical) (1- root-level)))))))
          (call-with-buf-read-page-cache
           relfilenode
           (lambda (read-leaf)
             (let ((probing-p nil))
               (flet ((probe (key predicate)
                        ;; A nested probe must neither release the outer leaf
                        ;; nor overwrite its scratch buffer.
                        (if probing-p
                            (call-with-buf-read-page-cache
                             relfilenode
                             (lambda (nested-reader)
                               (search-key key predicate nested-reader)))
                            (unwind-protect
                                 (progn
                                   (setf probing-p t)
                                   (search-key key predicate read-leaf))
                              (setf probing-p nil)))))
                 (declare (dynamic-extent #'probe))
                 (funcall function #'probe))))
           (and scratch (btree-probe-leaf-scratch scratch))))))))

(defun call-with-btree-equal-tid-probe (relfilenode function)
  "Call FUNCTION with an equality probe sharing a read lease."
  (call-with-btree-relation-read-lease
   relfilenode
   (lambda (lease)
     (declare (ignore lease))
     (call-with-btree-equal-tid-probe-unlocked relfilenode function))))

(defun btree-some-equal-tid (relfilenode key predicate)
  "Test equal TIDs without allocating a resumable cursor."
  (flet ((search-key (probe) (funcall probe key predicate)))
    (declare (dynamic-extent #'search-key))
    (call-with-btree-equal-tid-probe relfilenode #'search-key)))

(defun btree-scan-equal (relfilenode key callback)
  "Stream matching TIDs to CALLBACK until it returns :STOP.

Like PostgreSQL's nbtree.c:btgettuple loop over _bt_first/_bt_next in
nbtsearch.c, this retains a scan position and one leaf's matching TIDs. PostgreSQL
uses page pins, page locks, and sibling links to survive concurrent splits; this
tree has key-only separators and no sibling links, so hold its relation-scoped
read lease for the scan to preserve the actual leaf traversal order. Readers can
nest and share this lease; relation writers wait until all scans finish."
  (call-with-btree-equal-cursor
   relfilenode key
   (lambda (cursor lease)
     (declare (ignore lease))
     (loop for tid = (btree-cursor-next-tid cursor)
           while tid
           do (when (eq (funcall callback tid) :stop)
                (return-from btree-scan-equal :stop))))))

(defun btree-search-unlocked (relfilenode key)
  "Return matching heap TIDs in index order under the caller's relation lease."
  (let ((cursor (open-btree-equal-cursor-unlocked relfilenode key)))
    (loop for tid = (btree-cursor-next-tid cursor)
          while tid collect tid)))

(defun btree-search (relfilenode key)
  "Search one index while excluding its own concurrent page rewrites."
  (call-with-btree-relation-read-lock
   relfilenode (lambda () (btree-search-unlocked relfilenode key))))
