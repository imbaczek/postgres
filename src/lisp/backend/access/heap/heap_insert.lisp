;;;; Page publication, insert, bulk load and relation rewrites.

(in-package #:pg)

(defvar *heap-savepoint-undoing-p* nil)

(defun heap-savepoint-recording-p ()
  (and *backend* (backend-savepoints *backend*) (not *heap-savepoint-undoing-p*)))

(defmacro publish-heap-page (relfilenode block page &optional owned-p extending-p)
  "Stage a heap page and its visibility-map clear in the same WAL publication.
OWNED-P transfers PAGE, and :RECYCLE also permits reuse after WAL retires it.
Expand the ownership mode at the call site so scalar edits can supply local
buffer and visibility operations. Only insertions can request an EOF check."
  (let ((node (gensym "RELFILENODE-"))
        (number (gensym "BLOCK-")))
    `(let ((,node ,relfilenode)
           (,number ,block))
       (with-wal-page-batch
         ,@(when extending-p
             `((when ,extending-p
                 (current-page-generation (find :extension *held-heap-page-locks* :key #'page-lock-block))
                 (unless (= ,number (buf-nblocks ,node))
                   (ereport "40001" "heap length changed during extension")))))
         (buf-write ,node ,number ,page
                    ,@(when owned-p
                        (list :main (case owned-p ((:recycle :insert-heap) owned-p) (t :take-ownership)))))
         (visibilitymap-clear ,node ,number)
         t))))

(defmacro with-heap-publication ((node journal &optional inserts) &body body)
  "Make undo and dirty tracking visible together with a successful edit.
BODY publishes a prepared page and returns false on a stale proposal.
Prepare the journal locally before entering this noninterruptible section.
A canceled private edit must never restore over a later writer."
  (let ((file (gensym "NODE-")) (undo (gensym "UNDO-")) (count (gensym "INSERTS-")))
    `(let ((,file ,node) (,undo ,journal) ,@(when inserts `((,count ,inserts))))
       (sb-sys:without-interrupts
         (when (progn ,@body)
           (when ,undo (setf (backend-heap-undo-log *backend*) ,undo))
           (mark-dirty ,file)
           ,@(when inserts
               `((when ,count (note-maintenance-heap-publish ,file ,count))))
           t)))))

(defun publish-heap-insert-page (relfilenode block page offsets xmin maintenance-p inserted-count &optional extending-p)
  "Publish a page and tally INSERTED-COUNT for maintenance.
When a savepoint is active, journal one offset or a newest-first list of offsets."
  (let ((journal
          (when (heap-savepoint-recording-p)
            (let ((xid (xid32-of xmin))
                  (prior (backend-heap-undo-log *backend*)))
              (etypecase offsets
                (integer (cons (list :insert relfilenode block offsets xid) prior))
                (list (nconc (loop for offnum in offsets
                                   collect (list :insert relfilenode block offnum xid))
                             prior)))))))
    (with-heap-publication (relfilenode journal (and maintenance-p inserted-count))
      (publish-heap-page relfilenode block page :insert-heap extending-p))))

(declaim (sb-ext:maybe-inline write-heap-successor))

(defun write-heap-successor (page offset block offnum)
  (declare (inline page-set-u32))
  (page-set-u32 page (+ offset +heap-tuple-ctid-block-off+) block)
  (page-set-u16 page (+ offset +heap-tuple-ctid-offnum-off+) offnum)
  t)

(defun heap-page-add-tuple (page tuple block allow-reuse &optional (reuse-start-slot 1) compaction-scratch-cell)
  "Add TUPLE and associate its header with the stable line pointer."
  (declare (inline write-heap-successor))
  (multiple-value-bind (offnum reused-p offset)
      (page-add-item page tuple :allow-reuse allow-reuse :reuse-start-slot reuse-start-slot
                                :compaction-scratch-cell compaction-scratch-cell)
    (when offnum
      (write-heap-successor page offset block offnum))
    (values offnum reused-p)))

(defun heap-insert-space (tuple)
  "Space needed for a formed tuple and a new line pointer."
  (+ +size-of-item-id+ (maxalign (length tuple))))

(defun call-with-heap-insert-target (node fsm required function &optional bulk-p)
  "Call FUNCTION with an owned page, its block and whether slots can be reused.
An FSM entry is a hint. Read and test the actual page after taking its lock.
A busy earlier candidate falls back to extension to preserve lock order.
For a new block hold extension from the logical EOF lookup through publication.
Return the chosen block and the callback's non-NIL result."
  (declare (dynamic-extent function))
  (when (> required (- +blcksz+ +size-of-page-header+))
    (ereport "54000" "row is too large for a heap page"))
  (loop
    (multiple-value-bind (block capacity) (heap-fsm-take-page fsm required bulk-p)
      (unless block (return))
      (let ((result (call-with-heap-page-lock
                     node block
                     (lambda ()
                       (let ((page (buf-read node block)))
                         (when page (funcall function page block t))))
                     t)))
        (when (eq result :busy)
          ;; UPDATE has already locked a higher block. Preserve this hint
          ;; for another inserter but do not select it again in this attempt.
          (heap-fsm-record-page fsm block capacity)
          (return))
        (when result (return-from call-with-heap-insert-target (values block result))))))
  (with-heap-page-lock (node :extension)
    (let ((block (buf-nblocks node)))
      (values block (or (funcall function (wal-init-private-page) block nil)
                        (ereport "54000" "row is too large for a heap page"))))))

(defun heapam-insert (relfilenode columns values xmin cid &key maintenance-p)
  "Insert a tuple and return its block and line pointer."
  (let ((tuple (form-heap-tuple values columns xmin 0 cid 0 0))
        (fsm (heap-fsm-for-relation relfilenode)))
    (call-with-heap-insert-target
     relfilenode fsm (heap-insert-space tuple)
     (lambda (page block reuse-p)
       (multiple-value-bind (offnum reused-p)
           (heap-page-add-tuple page tuple block reuse-p)
         (let ((capacity (if (or reused-p (not offnum))
                             (heap-page-insert-capacity page)
                             (page-free-space page))))
           (when offnum
             (publish-heap-insert-page relfilenode block page offnum xmin maintenance-p 1 (not reuse-p)))
           (heap-fsm-record-page fsm block capacity))
         offnum)))))

(defun append-formed-heap-tuples (page block tuples)
  "Fill contiguous space on a private page with no reusable slots.
Unlike PAGE-ADD-ITEM, this writes the page boundaries once per batch.
Return the unconsumed list and the range of new slots, end exclusive.
The caller handles any fragmentation through ordinary page insertion."
  (declare (type (simple-array (unsigned-byte 8) (*)) page)
           (optimize (speed 3))
           (inline maxalign page-set-u32 page-set-lp write-heap-successor))
  (multiple-value-bind (upper slots lower) (slotted-page-limits page)
    (let* ((first (1+ slots))
           (slot first))
      (declare (type fixnum lower upper first slot))
      (loop while tuples
            for tuple of-type (simple-array (unsigned-byte 8) (*)) = (first tuples)
            for length = (length tuple)
            while (<= (+ +size-of-item-id+ (maxalign length)) (- upper lower))
            do (setf upper (copy-normal-page-item tuple page slot 0 length upper))
               (write-heap-successor page upper block slot)
               (pop tuples)
               (incf lower +size-of-item-id+)
               (incf slot))
      (setf (page-lower page) lower (page-upper page) upper)
      (values tuples first slot))))

(defun call-with-heap-rewrite-writer (node journal-xid function)
  "Pass FUNCTION a tuple sink for an empty, exclusively owned replacement heap.
Ordinary insertion publishes even partially filled pages at batch boundaries.
Keep the active page private until the next tuple needs another page.
Only then look for room left by larger rows on earlier pages.
Copy the supplied tuple before returning so the caller can reuse its bytes.
JOURNAL-XID identifies inserts for savepoint undo. VACUUM FULL preserves
historical XIDs in the supplied bytes and runs outside savepoints."
  (declare (dynamic-extent function)
           (inline maxalign page-set-u32 page-set-lp write-heap-successor))
  (when (and (null journal-xid) (heap-savepoint-recording-p))
    (error "A savepoint rewrite needs a journal XID"))
  (unless (zerop (buf-nblocks node))
    (error "Expected an empty replacement heap for relation ~d" node))
  (let ((fsm (heap-fsm-for-relation node))
        (page (page-init))
        (block 0)
        (next-block 1)
        (prior-slots 0)
        (largest-gap 0)
        (slot 0)
        (lower +size-of-page-header+)
        (upper +blcksz+))
    (declare (type fixnum block slot lower upper next-block prior-slots largest-gap)
             (type (simple-array (unsigned-byte 8) (*)) page))
    (labels ((publish ()
               (setf (page-lower page) lower (page-upper page) upper)
               (with-write-lock
                 (let ((offsets (when (heap-savepoint-recording-p)
                                  (loop for i from slot above prior-slots collect i))))
                   (publish-heap-insert-page node block page offsets journal-xid nil (- slot prior-slots))
                   (heap-fsm-record-page fsm block (- upper lower))
                   (setf largest-gap (max largest-gap (- upper lower))))))
             (next-page (needed)
               (publish)
               (let ((earlier (when (<= needed largest-gap)
                                (heap-fsm-take-page fsm needed))))
                 (if earlier
                     ;; All existing pages belong to this writer. No slot has been deleted.
                     (progn
                       (setf block earlier page (buf-read node block))
                       (multiple-value-setq (upper prior-slots lower) (slotted-page-limits page))
                       (setf slot prior-slots)
                       (when (< (- upper lower) needed)
                         (error "Stale space estimate for replacement heap ~d block ~d" node block)))
                     (progn
                       (setf block next-block page (page-init) slot 0 prior-slots 0
                             lower +size-of-page-header+ upper +blcksz+)
                       (incf next-block)))))
             (append-tuple (bytes)
               (declare (type (simple-array (unsigned-byte 8) (*)) bytes))
               (let ((needed (heap-insert-space bytes)))
                 (when (> needed (- upper lower))
                   (when (> needed (- +blcksz+ +size-of-page-header+))
                     (ereport "54000" "row is too large for a heap page"))
                   (next-page needed)))
               (incf slot)
               (incf lower +size-of-item-id+)
               (setf upper (copy-normal-page-item bytes page slot 0 (length bytes) upper))
               (write-heap-successor page upper block slot)))
      (declare (dynamic-extent #'append-tuple))
      (funcall function #'append-tuple)
      (when (plusp slot) (publish)))))

(defun heapam-insert-formed-tuples (relfilenode tuples xmin &key (return-tids-p t) compaction-scratch-cell)
  "Insert a bounded list of preformed tuples and return their TIDs in input order.
When RETURN-TIDS-P is false, report whether any tuples were supplied.
Each page remains private until its heap and
visibility-map changes publish together. As in C heap_multi_insert, the page
copy and publication are shared across rows, while each row gets a stable TID.
Tuple bytes are copied into the private page, so callers may reuse the tuple
buffers after this function returns. COMPACTION-SCRATCH-CELL lets the statement
reuse a private workspace across batches, allocated only when compaction runs."
  (when tuples
    (let ((fsm (heap-fsm-for-relation relfilenode))
          (bulk-p (consp (cdddr tuples)))
          (record-offsets-p (heap-savepoint-recording-p))
          (tids nil))
      (flet ((fill-page (page block allow-reuse)
               (let ((offsets nil)
                     (inserted-count 0)
                     (reuse-start-slot (and allow-reuse (page-first-unused-slot page))))
                 (flet ((record-slots (start end)
                          (setf reuse-start-slot end)
                          (incf inserted-count (- end start))
                          (when (or record-offsets-p return-tids-p)
                            (loop for offnum from start below end
                                  do (when record-offsets-p (push offnum offsets))
                                     (when return-tids-p (push (cons block offnum) tids))))))
                   (declare (inline record-slots))
                   (unless reuse-start-slot
                     (multiple-value-bind (rest first end) (append-formed-heap-tuples page block tuples)
                       (setf tuples rest)
                       (record-slots first end)))
                   ;; Once a contiguous append filled the available space,
                   ;; continue on another page as heap_multi_insert does.
                   ;; Retain the compaction path for a rejected first tuple
                   ;; or a page with reusable slots.
                   (when (and allow-reuse (zerop inserted-count))
                     (loop while tuples
                           for offnum = (heap-page-add-tuple page (first tuples) block t reuse-start-slot compaction-scratch-cell)
                           while offnum
                           do (pop tuples) (record-slots offnum (1+ offnum)))))
                 (let ((capacity (if allow-reuse
                                     (heap-page-insert-capacity page reuse-start-slot)
                                     (page-free-space page))))
                   (when (plusp inserted-count)
                     (publish-heap-insert-page relfilenode block page offsets xmin t inserted-count (not allow-reuse)))
                   (heap-fsm-record-page fsm block capacity (and bulk-p (plusp inserted-count)))
                   (plusp inserted-count)))))
        (loop while tuples
              do (call-with-heap-insert-target relfilenode fsm (heap-insert-space (first tuples)) #'fill-page bulk-p)))
      (if return-tids-p (nreverse tids) t))))
