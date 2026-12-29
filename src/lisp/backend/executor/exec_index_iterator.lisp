;;;; exec_index_iterator.lisp -- Stream index TIDs and manage heap pins and rescans.

(in-package #:pg)

(defun make-buffered-select-index-tid-iterator (table path environment &optional (key nil key-p))
  ;; Buffer matching TIDs under the index lease, then release the lease before
  ;; fetching heap tuples. The buffer may spill and is owned by the iterator.
  (let ((*datum-origin-capture* nil))
    (make-buffered-sql-iterator
     (lambda (emit)
       (let* ((index (select-scan-path-index path))
              (key (if key-p key (select-scan-index-key table path environment))))
         (when key
           (call-with-current-select-index-domain
            (pg-index-relfilenode index)
            (lambda ()
              (call-with-select-btree-cursor
               (pg-index-relfilenode index) key
               (lambda (cursor lease)
                 (call-with-select-index-cursor
                  cursor lease
                  (lambda (tid)
                    (check-for-interrupts)
                    (funcall emit (vector (car tid) (cdr tid)))))))))))
       (detach-select-index-scans)))))

(defstruct select-index-tid-state
  "Share the cursor and replay state between pull, close and release without
allocating a separate closure cell for each mutable variable."
  environment scan spare-scan buffered store reader chunk-reader key-reader
  (phase :pending :type (member :pending :started :retired))
  (pull-tid #'select-index-cursor-next-tid)
  (tid-row (make-array 2))
  (tid-scratch (cons nil nil)))

(defvar *session-index-leaf-scratch* nil
  "A backend-local cell holding at most one spare leaf image between scans.
A live cursor takes the page out of the cell, so nested scans cannot overwrite
its unread TIDs. Detaching clones keep their own scratch and never donate it.")

(defun unregister-select-index-probe (state)
  "Unlink the private scan on EOF or close. An equality rescan can keep its
cursor. A range scan can return its private copy after discarding the stack.
Detached scans retain their spool and no longer own a leaf."
  (declare (type select-index-tid-state state))
  (with-slots (scan spare-scan) state
    (when scan
      (close-index-only-visibility (select-index-scan-visibility scan))
      (if (eq scan (first *select-index-scans*))
          (pop *select-index-scans*)
          (setf *select-index-scans* (remove scan *select-index-scans* :test #'eq)))
      (let ((cursor (select-index-scan-cursor scan)))
        (cond
          ((and *session-index-leaf-scratch* (btree-scan-cursor-p cursor)
                (car (select-index-scan-leaf-scratch scan)))
           (setf (btree-scan-cursor-stack cursor) nil
                 (car *session-index-leaf-scratch*) (shiftf (car (select-index-scan-leaf-scratch scan)) nil)))
          ((and (btree-equal-cursor-p cursor) (btree-equal-cursor-lease cursor)
                (select-index-scan-borrowed-lease-p scan))
           (clear-btree-equal-cursor cursor)
           (setf (select-index-scan-lease scan) nil
                 spare-scan scan))))
      (setf scan nil))))

(defun start-select-index-tids (state node table path environment snapshot)
  (declare (type select-index-tid-state state))
  (with-slots (phase scan spare-scan buffered pull-tid key-reader) state
    (setf phase :started)
    (let ((key (if key-reader (funcall key-reader environment)
                   (select-scan-index-key table path environment))))
      (when key
        (let ((lease (borrow-select-index-lease node)))
          (if lease
              (let* ((reuse (and (vectorp key) (shiftf spare-scan nil)))
                     (cursor (open-select-index-cursor-unlocked
                              node key lease (and reuse (select-index-scan-cursor reuse)))))
                (when reuse
                  (setf (select-index-scan-cursor reuse) cursor
                        (select-index-scan-lease reuse) lease))
                (setf scan (or reuse (make-select-index-scan :cursor cursor :lease lease :borrowed-lease-p t)))
                (when (btree-scan-cursor-p cursor)
                  (when *session-index-leaf-scratch*
                    (setf (car (select-index-scan-leaf-scratch scan))
                          (shiftf (car *session-index-leaf-scratch*) nil)))
                  (when (eq (select-scan-path-kind path) :index-only-scan)
                    (setf (select-index-scan-visibility scan)
                          (open-index-only-visibility table (select-scan-path-index path) snapshot lease)))
                  ;; The puller advances the frame by one consumed item,
                  ;; so the projected slot still belongs to this TID.
                  #+x86-64 (setf pull-tid (make-btree-plain-leaf-tid-puller)))
                (push scan *select-index-scans*))
              ;; A prior park may have released the surrounding group.
              (setf buffered (make-buffered-select-index-tid-iterator table path environment key))))))))

(defun next-detached-select-index-tid (state spool)
  (declare (type select-index-tid-state state))
  (with-slots (reader store chunk-reader tid-row) state
    (unless reader
      (setf store (adopt-sealed-query-row-spool spool)
            ;; The chunk reader only reads bytes from the sealed store.
            reader (make-query-replay-reader store :borrow-memory-p t)
            chunk-reader (make-select-index-tid-chunk-reader)))
    (loop
      (multiple-value-bind (block offnum) (next-select-index-chunk-tid chunk-reader)
        (when block
          (setf (svref tid-row 0) block (svref tid-row 1) offnum)
          (return (values tid-row t))))
      (multiple-value-bind (row present-p) (sql-iterator-next reader)
        (unless present-p (return (values nil nil)))
        (reset-select-index-tid-chunk-reader chunk-reader row)))))

(defun select-index-probe-has-replay-p (state)
  "Replay resources require a full close before the join can publish a result."
  (declare (type select-index-tid-state state))
  (with-slots (scan buffered store) state
    (or buffered store (and scan (select-index-scan-spool scan)))))

(defun release-select-index-tid-state (state)
  "Drop the outer row and any unread cursor or replay data even on early LIMIT.
A join can keep the reopener alive through many subsequent memo hits."
  (declare (type select-index-tid-state state))
  (with-slots (environment buffered store reader chunk-reader phase) state
    (when (select-index-probe-has-replay-p state)
      (setf phase :retired buffered nil store nil reader nil chunk-reader nil))
    (unregister-select-index-probe state)
    (setf environment nil)))

(defun make-lossy-index-tid-iterator (path)
  "Use the same visible-tuple reader as a B-tree, with the full filter above it."
  (multiple-value-bind (pull retire) (make-lossy-index-puller path)
    (let ((row (vector 0 0)))
      (make-sql-iterator
       (lambda ()
         (let ((tid (funcall pull)))
           (when tid
             (setf (svref row 0) (packed-tid-block tid)
                   (svref row 1) (packed-tid-offset tid))
             (values row t))))
       retire))))

(defun make-select-index-tid-iterator (table path environment &optional restart-pair snapshot)
  "Pull TIDs under the active index group, or read a detached scan's sealed tail.
RESTART-PAIR admits only the portal's isolated prefix reader. A pause
copies an active cursor's tail before releasing the group's lease.
Closing either scan discards its unread cursor without a copy.
The iterator may reuse its TID vector. Read both slots before pulling again.
Return the private TID state as a second value only for a streaming scan."
  (unless (btree-index-p (select-scan-path-index path))
    (return-from make-select-index-tid-iterator (make-lossy-index-tid-iterator path)))
  (unless *iterator-index-scan-domain-p*
    (return-from make-select-index-tid-iterator
      (make-buffered-select-index-tid-iterator table path environment)))
  (let ((node (pg-index-relfilenode (select-scan-path-index path)))
        (state (make-select-index-tid-state :environment environment))
        (restart (when restart-pair (make-restarting-range-puller restart-pair))))
    (with-slots (scan buffered store phase pull-tid tid-row tid-scratch) state
      (values
       (make-sql-iterator
        (lambda ()
          (block next
            (when (eq phase :pending)
              (start-select-index-tids state node table path (select-index-tid-state-environment state) snapshot))
            (when buffered (return-from next (sql-iterator-next buffered)))
            (when scan
              (let ((spool (select-index-scan-spool scan)))
                (if spool
                    (next-detached-select-index-tid state spool)
                    (let ((tid (if restart
                                   (funcall restart scan pull-tid tid-scratch)
                                   (pull-held-index-tid scan pull-tid tid-scratch))))
                      (if tid
                          (progn
                            (setf (svref tid-row 0) (car tid) (svref tid-row 1) (cdr tid))
                            (values tid-row t))
                          (progn
                            (unregister-select-index-probe state)
                            (values nil nil)))))))))
        (lambda ()
          (unwind-protect (close-sql-iterator buffered)
            (when scan
              (if store
                  (close-query-replay-store store)
                  (when (select-index-scan-spool scan)
                    (close-query-row-spool (select-index-scan-spool scan)))))))
        (lambda () (release-select-index-tid-state state)))
       state))))

(defconstant +index-scan-terminal-cache-min-page-acquisitions+ 8)

(defstruct index-rescan-layout
  "Bound key reader and output layout for a parameterized index scan. Each open scan
owns its LIMIT counter, cursor, visibility state and page handle."
  key-reader presence placement reader limit text-sample)

(defun make-index-probe-reopener (iterator state snapshot demand reset-heap)
  "Reset an idle join-owned scan in place, like ExecReScanIndexScan.
After an explicit close, allocate a new handle so stale callers cannot
pull or close the next scan. Detached and buffered probes retire on close."
  (declare (type select-index-tid-state state))
  (let ((idle-p nil)
        (next (sql-iterator-next-function iterator))
        (close (sql-iterator-close-function iterator))
        (release (sql-iterator-release-function iterator)))
    (values
     (lambda (outer)
       (with-slots (environment phase pull-tid) state
         (cond
           ((and *iterator-index-scan-domain-p*
                 (eq snapshot *current-snapshot*) (eq demand *select-toast-demand*)
                 (not (eq phase :retired))
                 (or (null (sql-iterator-release-function iterator))
                     (and idle-p (eq *sql-open-iterators* (sql-iterator-registry iterator)))))
            (unless (sql-iterator-release-function iterator)
              (setf iterator (make-sql-iterator next close release)))
            (setf idle-p nil phase :pending environment outer
                  pull-tid #'select-index-cursor-next-tid)
            (funcall reset-heap iterator)
            iterator)
           (idle-p
            (close-sql-iterator iterator)
            nil))))
     (lambda (current)
       ;; Only a private streaming probe can end with release alone.
       ;; A detached or buffered scan also needs its replay close callback.
       (sb-sys:without-interrupts
         (when (and (eq current iterator) (not idle-p)
                    (sql-iterator-release-function iterator)
                    (not (select-index-probe-has-replay-p state)))
           (funcall release)
           (setf idle-p t)))))))

(defun claim-index-heap-rescan-pins (lease)
  "Extend an active index pin directory once for one heap reader.
Only the claiming closure may look up heap blocks. Another scan sharing
the lease can have a different snapshot or command ID. The lease owns
all handles through detachment or release, even if the reader drops its
directory after a snapshot change."
  (let ((pins (btree-read-lease-pins lease)))
    (when (and pins (= (length pins) +btree-rescan-index-pins+))
      (setf (btree-read-lease-pins lease)
            (replace (make-array (+ +btree-rescan-index-pins+ +btree-rescan-leaf-pins+)
                                 :initial-element nil)
                     pins)))))

(defun acquire-index-heap-rescan-page (directory handle node block)
  "Give HANDLE its own borrow so a suspended scan survives lease release.
A private buffer from a spill or admission failure cannot supply a pin.
As for index leaves, collisions and rejected slots use ordinary reads."
  (let* ((slot (+ +btree-rescan-index-pins+ (mod block +btree-rescan-leaf-pins+)))
         (pin (svref directory slot)))
    (cond
      ((null pin)
       (setf pin (make-btree-rescan-pin) (svref directory slot) pin)
       (let ((page (buf-acquire-read-page handle node block)))
         (when (and page (buf-borrow-retainable-p handle) (buf-borrow-page pin page))
           (setf (btree-rescan-pin-block pin) block))
         page))
      ((and (eql block (btree-rescan-pin-block pin))
            (eq *buf-borrowed-pages* (buf-page-handle-borrow-registry pin)))
       (buf-borrow-page handle (buf-page-handle-page pin)))
      (t (buf-acquire-read-page handle node block)))))

(defun make-index-heap-rescan-reader (state node snapshot)
  "Reuse a private image or bounded pins across probes of a registered
primary snapshot. As in heapam_index_heap_fetch, every TID still goes
through the line pointer and visibility checks. The index lease fixes the
TID stream. MVCC protects visible heap versions from pruning and excludes
later foreign writes. Own writes and private replacements must read afresh."
  (unless (and *backend* (not (backend-xid *backend*))
               (eq snapshot (statement-protection-snapshot nil))
               (not (recovery-in-progress-p)))
    (return-from make-index-heap-rescan-reader nil))
  (let ((owner nil) (previous nil) (candidate nil) (cached nil) (image nil) (directory nil)
                    (backend *backend*) (cid (snapshot-curcid snapshot)))
    (lambda (handle block)
      (let* ((scan (select-index-tid-state-scan state))
             ;; Detachment clears the cursor. Only streaming equality
             ;; rescans under a nonwriter group lease carry a cursor lease.
             (cursor (and scan (select-index-scan-cursor scan)))
             (lease (and (btree-equal-cursor-p cursor)
                         (btree-equal-cursor-lease cursor))))
        (cond
          ((or (not lease) (not (btree-read-lease-active-p lease))
               (btree-read-lease-writer-reentrant-p lease)
               (not (eq snapshot *current-snapshot*))
               (not (eq snapshot (statement-protection-snapshot nil)))
               (not (eql cid (snapshot-curcid snapshot)))
               (not (eq backend *backend*)) (backend-xid backend)
               (transaction-has-relation-replacements-p backend))
           (setf owner nil cached nil candidate nil previous nil directory nil)
           (buf-acquire-read-page handle node block))
          ((and (eq owner lease) (eql cached block))
           (assert (null (buf-page-handle-page handle)))
           (setf (buf-page-handle-page handle) image))
          (t
           (unless (eq owner lease)
             (setf owner lease cached nil candidate nil previous nil directory nil))
           (when (and (null directory) previous (not (eql previous candidate)) (not (eql candidate block)))
             ;; Two block changes without a repeat suggest scattered probes.
             (setf directory (claim-index-heap-rescan-pins lease)))
           (let ((page (if directory
                           (acquire-index-heap-rescan-page directory handle node block)
                           (buf-acquire-read-page handle node block))))
             ;; Three matching misses avoid copying on isolated pairs.
             ;; Publish only a complete image, even on cancellation.
             (when (and page (eql block (shiftf previous candidate block))
                        (eql block previous))
               (setf cached nil
                     image (if image (replace image page) (copy-seq page))
                     cached block))
             page)))))))

(declaim (inline decode-visible-index-row))

(defun decode-visible-index-row (page offset limit infomask table columns snapshot canonical-reader
                                 &key destination only-slot reusable-p demand wire-text-slots text-sample)
  "Decode an already visible index tuple with the scan's projection and TOAST demand."
  (let ((row (and canonical-reader (funcall canonical-reader page offset limit infomask destination))))
    (if row
        (values row nil)
        (multiple-value-bind (values physical-compressed)
            (deform-heap-tuple page columns :start offset :limit limit
              :metadata :compression :text-sample text-sample :wire-text-slots wire-text-slots
              :destination (and (or only-slot reusable-p) destination)
              :demand only-slot :decode-through only-slot)
          (materialize-select-row table values snapshot physical-compressed :demand demand)))))

(defun index-scan-row-reader (columns destination only-slot capture-p wire-text-slots)
  "Choose the decoder lazily on the first TID. Empty probes need no layout."
  (unless capture-p
    (or (and destination (make-fixed-slot-reader columns only-slot))
        (make-canonical-heap-row-reader columns wire-text-slots))))

(defstruct (index-heap-handle (:include buf-page-handle))
  "One heap image and its visibility caches. Only terminal XID states
can cross a page change or a rescan under the same snapshot."
  cached-block visibility (acquisitions 0) terminal-status-cache)

(defun release-index-heap-page (handle forget-p)
  (declare (type (or null index-heap-handle) handle))
  (when handle
    (with-slots (cached-block visibility terminal-status-cache) handle
      (setf cached-block nil)
      (when forget-p (setf visibility nil terminal-status-cache nil))
      (when (buf-page-handle-page handle) (buf-release-page handle)))))

(defun index-scan-heap-page (handle node block rescan-reader stats)
  "Pin the requested block. A repeated TID on the current page needs
another visibility check but no acquisition."
  (declare (type index-heap-handle handle))
  (with-slots (cached-block visibility acquisitions terminal-status-cache) handle
    (unless (eql block cached-block)
      (release-index-heap-page handle nil)
      (when stats (incf (index-only-stats-heap-reads stats)))
      (when (if rescan-reader (funcall rescan-reader handle block)
                (buf-acquire-read-page handle node block))
        (setf visibility (reset-heap-page-visibility visibility))
        (when (and (null terminal-status-cache)
                   (= (incf acquisitions) +index-scan-terminal-cache-min-page-acquisitions+))
          (setf terminal-status-cache (make-clog-terminal-status-cache)))
        (setf cached-block block)))
    (buf-page-handle-page handle)))

(defun make-index-only-recheck-reader (state layout)
  "Use the leaf for projection after the heap proved this TID visible,
as in tableam_index_fill_ios_slot. Check the original lease after the
heap read. A detached tail must deform the heap tuple instead."
  (lambda (page offset limit infomask destination)
    (declare (ignore page offset limit infomask))
    (let* ((scan (select-index-tid-state-scan state))
           (proof (and scan (select-index-scan-visibility scan))))
      (when (and proof (index-only-visibility-current-p proof))
        (btree-scan-current-values (select-index-scan-cursor scan) layout destination)))))

(defun make-select-index-scan-iterator (table path snapshot relation relations environment capture-p demand wire-text-slots
                                        &key row-destination only-slot rescan reusable-p rejector project-visible restart-pair index-only-stats return-layout)
  "Read TIDs against SNAPSHOT, holding at most one shared heap buffer.
ONLY-SLOT limits decoding. REJECTOR can skip proven mismatches.
PROJECT-VISIBLE replaces decoding and filtering for a terminal scan.
It returns a borrowed output vector or NIL to skip the tuple.
Streaming joins must close before reopening unless finish succeeds."
  (declare (inline page-lp-count page-lower page-get-lp page-u16 page-u32))
  (multiple-value-bind (tids state) (make-select-index-tid-iterator table path environment restart-pair snapshot)
    (when (and state rescan)
      (setf (select-index-tid-state-key-reader state) (index-rescan-layout-key-reader rescan)))
    (let* ((reopen-state (and reusable-p rescan state))
           (next-tid (sql-iterator-next-function tids))
           (release-tids (sql-iterator-release-function tids))
           (presence (if rescan (index-rescan-layout-presence rescan)
                         (vector (ensure-select-source-identity relation))))
           (placement (if rescan (index-rescan-layout-placement rescan)
                          (make-select-scan-row-placement relations relation)))
           (node (pg-class-relfilenode table))
           (columns (pg-class-columns table))
           (text-sample (and rescan (index-rescan-layout-text-sample rescan)))
           (canonical-reader (if rescan (index-rescan-layout-reader rescan) :unbound))
           (rescan-reader (and reopen-state snapshot (make-index-heap-rescan-reader state node snapshot)))
           (layout (when (eq (select-scan-path-kind path) :index-only-scan)
                     (or return-layout (index-return-layout (select-scan-path-index path) table))))
           (handle nil)
           (trial-rows 8)
           (remaining (and rescan (index-rescan-layout-limit rescan))))
      (setf (sql-iterator-next-function tids)
            (lambda ()
              ;; The caller polled for the first pull.
              (loop
                (multiple-value-bind (tid present) (funcall next-tid)
                  (unless present
                    (release-index-heap-page handle (not reopen-state))
                    (return (values nil nil nil)))
                  (when layout
                    (let* ((scan (and state (select-index-tid-state-scan state)))
                           (row (index-only-current-row
                                 (and scan (select-index-scan-visibility scan))
                                 (and scan (select-index-scan-cursor scan))
                                 layout (aref tid 0) index-only-stats row-destination)))
                      (when row
                        (return (placed-scan-row placement row nil presence)))))
                  (unless handle
                    (setf handle (make-index-heap-handle))
                    (when (and (not project-visible) (eq canonical-reader :unbound))
                      (setf canonical-reader
                            (if (and layout state)
                                (make-index-only-recheck-reader state layout)
                                (index-scan-row-reader columns row-destination only-slot capture-p wire-text-slots)))))
                  (let ((block (aref tid 0))
                        (offnum (aref tid 1))
                        (*datum-origin-capture* capture-p))
                    (let ((page (index-scan-heap-page handle node block rescan-reader index-only-stats)))
                      (when page
                        (with-visible-heap-item (page offnum offset length infomask)
                            (snapshot (index-heap-handle-visibility handle)
                                      (index-heap-handle-terminal-status-cache handle))
                          (cond (project-visible
                                 (let ((row (funcall project-visible page offset (+ offset length) infomask)))
                                   (when row (return (values row t nil nil presence)))))
                                ((or (not rejector)
                                     ;; Stop trying a prefilter that saved no decoding.
                                     ;; Survivors still run WHERE.
                                     (cond ((nth-value 1 (funcall rejector page offset (+ offset length) infomask))
                                            (setf trial-rows nil) nil)
                                           (t (when (and trial-rows (zerop (decf trial-rows))) (setf rejector nil))
                                              t)))
                                 (multiple-value-bind (row origins)
                                     (decode-visible-index-row page offset (+ offset length) infomask table columns
                                                               snapshot canonical-reader :destination row-destination
                                                               :text-sample text-sample
                                                               :only-slot only-slot :reusable-p reopen-state
                                                               :demand demand :wire-text-slots wire-text-slots)
                                   (return (placed-scan-row placement row origins presence))))))))))
                ;; Rejected or invisible tuples can require an unbounded walk.
                (check-for-interrupts)
                (unless (sql-iterator-next-function tids) (return (values nil nil nil)))))
            (sql-iterator-release-function tids)
            (lambda ()
              (unwind-protect
                   (when release-tids (funcall release-tids))
                (when (and reopen-state row-destination) (fill row-destination nil))
                (release-index-heap-page
                 handle (or (not reopen-state) (eq (select-index-tid-state-phase reopen-state) :retired))))))
      (when remaining
        (let ((pull (sql-iterator-next-function tids)))
          (setf (sql-iterator-next-function tids)
                (lambda ()
                  (when (plusp remaining)
                    (decf remaining)
                    (funcall pull))))))
      (multiple-value-bind (reopen finish)
          (when reopen-state
            (make-index-probe-reopener
             tids state snapshot demand
             (lambda (new)
               (setf tids new
                     remaining (index-rescan-layout-limit rescan)))))
        (values tids reopen finish)))))
