;;;; Heap tuple claims, successor links, page updates and savepoint undo.

(in-package #:pg)

(defun heap-savepoint-header-entry (relfilenode block offnum page offset)
  (list :header relfilenode block offnum
        (page-u32 page (+ offset +heap-tuple-xmin-off+))
        (page-u32 page (+ offset +heap-tuple-xmax-off+))
        (page-u32 page (+ offset +heap-tuple-cid-off+))
        (page-u16 page (+ offset +heap-tuple-infomask-off+))
        (page-u32 page (+ offset +heap-tuple-ctid-block-off+))
        (page-u16 page (+ offset +heap-tuple-ctid-offnum-off+))))

(defmacro with-heap-tuple-edit ((page offset relfilenode block offnum &optional owned-p)
                                &body body)
  "Mutate one live tuple and publish its page after a complete edit.
With OWNED-P, BODY must keep the private page local to the edit."
  (let ((relfilenode-value (gensym "RELFILENODE-"))
        (block-value (gensym "BLOCK-"))
        (offnum-value (gensym "OFFNUM-"))
        (page-value (gensym "PAGE-"))
        (tuple-offset (gensym "TUPLE-OFFSET-"))
        (tuple-length (gensym "TUPLE-LENGTH-"))
        (journal (gensym "JOURNAL-")))
    `(let* ((,relfilenode-value ,relfilenode)
            (,block-value ,block)
            (,offnum-value ,offnum))
       (with-heap-page-lock (,relfilenode-value ,block-value)
         (let ((,page-value (buf-read ,relfilenode-value ,block-value)))
           (when ,page-value
             (with-live-page-item (,page-value ,offnum-value
                                               ,tuple-offset ,tuple-length)
               (check-heap-item-bounds ,page-value ,tuple-offset ,tuple-length)
               (let ((,page ,page-value)
                     (,offset ,tuple-offset)
                     (,journal (when (heap-savepoint-recording-p)
                                 (cons (heap-savepoint-header-entry ,relfilenode-value ,block-value
                                                                    ,offnum-value ,page-value ,tuple-offset)
                                       (backend-heap-undo-log *backend*)))))
                 (multiple-value-prog1
                     (progn ,@body)
                   (with-heap-publication (,relfilenode-value ,journal)
                     (publish-heap-page ,relfilenode-value ,block-value ,page-value ,owned-p)))))))))))

(declaim (inline heap-tuple-inserted-by-p))

(defun heap-tuple-inserted-by-p (page offset xid)
  "Match the on-page xmin that requires a combo command ID on delete.
A speculative edit must leave transaction-local command IDs untouched."
  (= (page-u32 page (+ offset +heap-tuple-xmin-off+)) (xid32-of xid)))

;; Like storage/itemptr.h, reserve a CTID outside the heap address
;; space. It belongs to the deleting XID and has meaning only after
;; that transaction commits. A reader must never follow it locally.
(defconstant +moved-partitions-block+ #xffffffff)
(defconstant +moved-partitions-offset+ #xfffd)

(defun heap-tuple-moved-partitions-p (tuple)
  (and (eql (htup-ctid-block tuple) +moved-partitions-block+)
       (eql (htup-ctid-offnum tuple) +moved-partitions-offset+)))

(defun write-heap-delete-header (page offset xmax cid next-block next-offnum &optional moving-p)
  "Replace xmax, CID and CTID in the same private page edit. A plain
delete restores the self link, even after an aborted update or move."
  ;; Preserve an own insertion's cmin alongside cmax in the existing CID field.
  ;; The infomask distinguishes the transaction-local combo ID from an ordinary CID.
  (let* ((mask (page-u16 page (+ offset +heap-tuple-infomask-off+)))
         (own-insert (heap-tuple-inserted-by-p page offset xmax))
         (old-cid (page-u32 page (+ offset +heap-tuple-cid-off+)))
         (cmin (if (and own-insert (logtest +heap-combo-cid+ mask))
                   (combo-command-id-values xmax old-cid) old-cid))
         (stored (if own-insert (make-combo-command-id xmax cmin cid) cid)))
    (page-set-u32 page (+ offset +heap-tuple-xmax-off+) (xid32-of xmax))
    (page-set-u32 page (+ offset +heap-tuple-cid-off+) stored)
    (page-set-u16 page (+ offset +heap-tuple-infomask-off+)
                  (if own-insert (logior mask +heap-combo-cid+)
                      (logandc2 mask +heap-combo-cid+)))
    (write-heap-successor page offset (if moving-p +moved-partitions-block+ next-block)
                          (if moving-p +moved-partitions-offset+ next-offnum))))

(defun prepare-heap-claims (relfilenode block page items xid cid &optional successors moving-p)
  "Edit only the owned PAGE and a local undo list. Publish neither until
the claim succeeds. An in-place UPDATE consumes one successor per item.
MOVING-P marks all deletions as moves to another heap."
  (assert (not (and moving-p successors)))
  (let* ((update-p (not (null successors)))
         (claim (when (and *wal-ready* *wal-row-page-write-p* *backend* (eql xid (backend-xid *backend*)))
                  (wal-prepare-heap-claim page items xid)))
         (recording (heap-savepoint-recording-p))
         (journal (and recording (backend-heap-undo-log *backend*))))
    (dolist (item items)
      (when recording
        (push (heap-savepoint-header-entry relfilenode block (car item) page (cdr item))
              journal))
      (when update-p (assert successors))
      (let ((tid (when update-p (pop successors))))
        (write-heap-delete-header page (cdr item) xid cid
                                  (if tid (car tid) block) (if tid (cdr tid) (car item)) moving-p)))
    (values journal successors (when claim (wal-finish-heap-claim claim page items)))))

(defun install-heap-claims (node block page journal claim &optional lock generation)
  "Recheck the source under WAL just before staging. Build the map clear
from its newest bytes so edits to a different heap page survive."
  (with-heap-publication (node journal)
    (with-visibilitymap-page-batch (node block 0)
      (when (or (not lock) (= generation (current-page-generation lock)))
        (buf-write node block page :main
                   (if *wal-dirty-page-recycle-pool* :recycle :take-ownership) nil 0 claim)
        t))))

(defun publish-heap-claims (relfilenode block page items xid cid &optional successors moving-p)
  "Publish validated deletions or update links in a single private page edit.
For UPDATE, consume one successor TID per item in order and return
the remaining list tail as the second value.
Keep undo entries local until publication succeeds so savepoint rollback only
sees page edits that reached the buffer manager."
  (multiple-value-bind (journal remaining claim)
      (prepare-heap-claims relfilenode block page items xid cid successors moving-p)
    (install-heap-claims relfilenode block page journal claim)
    (values t remaining)))

(defun heapam-set-page-xmax (relfilenode block offnums xmax cid &optional moving-p)
  "Mark a single deletion or prevalidated TOAST chunks in one publication.
The caller holds the row or TOAST index lease. Reread under the page lock
to preserve concurrent changes to neighboring chunks, including undo."
  (with-heap-page-lock (relfilenode block)
    (let ((page (buf-read relfilenode block))
          (items nil))
      (unless page (return-from heapam-set-page-xmax nil))
      (dolist (offnum offnums)
        (unless (with-live-page-item (page offnum offset length)
                  (check-heap-item-bounds page offset length)
                  (push (cons offnum offset) items))
          (return-from heapam-set-page-xmax nil)))
      (publish-heap-claims relfilenode block page (nreverse items) xmax cid nil moving-p))))

(defun heapam-set-xmax (relfilenode block offnum xmax cid &optional moving-p)
  (let ((slots (list offnum)))
    (declare (dynamic-extent slots))
    (heapam-set-page-xmax relfilenode block slots xmax cid moving-p)))

(defun validate-heap-page-claims (relfilenode block candidates xid &optional end proposal-p)
  "Validate a private copy of a page of distinct scan TIDs.
Return live (offnum . offset) pairs and the private page, or NIL for scalar
rechecks. END is the exclusive list tail for this page.
Same-page DELETE may supply just the offsets after full qualification.
The snapshot protects the candidates against reuse. An optimistic DELETE
checks row locks at publication and leaves own inserts to the scalar path
so preparing the proposal cannot allocate a combo command ID."
  (let* ((page (buf-read relfilenode block))
         (items nil)
         (committed-xid-cache (list nil))
         (state (make-heap-page-visibility committed-xid-cache))
         (my-xid (and *backend* (backend-xid *backend*))))
    (declare (dynamic-extent committed-xid-cache state))
    (unless page (return-from validate-heap-page-claims nil))
    (loop for tail on candidates until (eq tail end)
          for candidate = (first tail)
          do (let ((offnum (if (integerp candidate) candidate (htup-offnum candidate))))
               (unless (with-live-page-item (page offnum offset length)
                         (check-heap-item-bounds page offset length)
                         ;; Leave conflicts, including an aborted xmax, to the scalar
                         ;; path. No candidate is changed if any one needs rechecking.
                         (when (and (zerop (page-u32 page (+ offset +heap-tuple-xmax-off+)))
                                    (if proposal-p
                                        (not (heap-tuple-inserted-by-p page offset xid))
                                        (not (on-conflict-row-lock-owner relfilenode block offnum xid)))
                                    (heap-page-item-visibility page offset *current-snapshot* my-xid state))
                           (push (cons offnum offset) items)))
                 (return-from validate-heap-page-claims nil))))
    (values (nreverse items) page)))

(defun install-heap-updates (relfilenode claims tuples xid cid)
  "All source pages stay locked. Revalidate any source that also received
successors because insertion may have compacted it. Once a successor has
been published, abort on failure instead of retrying these rows."
  (let* ((tids (heapam-insert-formed-tuples relfilenode tuples xid))
         (remaining tids))
    (assert tids)
    (loop for (block group end items page) in claims
          do (when (assoc block tids)
               (multiple-value-setq (items page)
                 (validate-heap-page-claims relfilenode block group xid end))
               (unless items
                 (ereport "XX001" "lost update target during heap insertion")))
             (setf remaining (nth-value 1 (publish-heap-claims relfilenode block page items xid cid remaining))))
    (assert (null remaining))
    tids))

(defun heapam-update-page-candidates (relfilenode candidates tuples xid cid)
  "Lock the bounded set of source pages and validate them all before inserting.
Hold extension first so the insertion can append without waiting for a
second writer that holds another source page."
  (assert (= (length candidates) (length tuples)))
  (labels ((claim (tail claims)
             (if tail
                 (let* ((block (htup-block (first tail)))
                        (end (member-if (lambda (tuple) (/= block (htup-block tuple))) tail)))
                   (when end (assert (< block (htup-block (first end)))))
                   (with-heap-page-lock (relfilenode block)
                     (multiple-value-bind (items page) (validate-heap-page-claims relfilenode block tail xid end)
                       (when items (claim end (cons (list block tail end items page) claims))))))
                 (install-heap-updates relfilenode (nreverse claims) tuples xid cid))))
    (with-heap-page-lock (relfilenode :extension)
      (claim candidates nil))))

(defun try-heap-page-delete (lock candidates xid cid &optional moving-p)
  "Prepare a DELETE from owned bytes while other writers can proceed.
Validate conflicts under the page lock. An ON CONFLICT claim
can acquire a row without changing its page. Return :RETRY only if our
private copy was superseded before any part of it was published."
  (let ((node (page-lock-node lock))
        (block (page-lock-block lock))
        (generation (current-page-generation lock)))
    (multiple-value-bind (items page)
        (validate-heap-page-claims node block candidates xid nil t)
      (when items
        (multiple-value-bind (journal remaining claim) (prepare-heap-claims node block page items xid cid nil moving-p)
          (declare (ignore remaining))
          (check-for-interrupts)
          (call-with-heap-page-content
           lock
           (lambda ()
             (check-for-interrupts)
             (unless (loop for (offnum) in items
                             thereis (on-conflict-row-lock-owner node block offnum xid))
               (or (install-heap-claims node block page journal claim lock generation)
                   :retry)))))))))

(defun heapam-delete-page-candidates (relfilenode block candidates xid cid &key toast-columns moving-p)
  "Delete qualified same-page CANDIDATES in one publication, or return NIL.
The statement retains the snapshot that protects candidate TIDs from reuse.
Its writer admission and logical capture decision must precede this call.
When TOAST-COLUMNS is supplied, also return the claimed versions' external pointers.
Collect them from physical tuples after validating the whole batch. Scan rows
may omit attributes needed for cleanup, including dropped columns."
  (when (and *wal-ready* *backend* (not *wal-page-batch*) (not toast-columns)
             (not (recovery-in-progress-p))
             (not (current-relation-replacement relfilenode :main))
             (not (current-relation-replacement relfilenode :visibility)))
    (call-with-page-lock-pin
     relfilenode :main block
     (lambda (lock)
       (loop repeat 2
             for result = (try-heap-page-delete lock candidates xid cid moving-p)
             unless (eq result :retry)
               do (return-from heapam-delete-page-candidates result)
             do (note-storage-event :page-retries)))))
  ;; A hot page falls back to one uninterrupted guarded edit.
  (with-heap-page-lock (relfilenode block)
    (multiple-value-bind (items page) (validate-heap-page-claims relfilenode block candidates xid)
      (unless items (return-from heapam-delete-page-candidates nil))
      (let ((pointers
              (when toast-columns
                (loop for (offnum . offset) in items
                      when (logtest +heap-hasexternal+
                                    (page-u16 page (+ offset +heap-tuple-infomask-off+)))
                        append (let* ((limit (+ offset (nth-value 2 (page-get-lp page offnum))))
                                      (row (deform-heap-tuple page toast-columns :metadata :none
                                                                                 :start offset :limit limit)))
                                 (loop for value across row
                                       when (heap-external-varlena-p value) collect value))))))
        (values (publish-heap-claims relfilenode block page items xid cid nil moving-p) pointers)))))

(defun heapam-set-ctid (relfilenode block offnum ctid-block ctid-offnum)
  (with-heap-tuple-edit (page offset relfilenode block offnum :recycle)
    (write-heap-successor page offset ctid-block ctid-offnum)))

(defun undo-heap-savepoint-entry (entry xid)
  "Undo a tuple in place without resetting unrelated edits on the same page."
  (destructuring-bind (kind node block offnum xmin &optional xmax old-cid mask ctid-block ctid-offnum) entry
    (unless
        (with-heap-tuple-edit (page offset node block offnum :take-ownership)
          (let ((live-xmin (page-u32 page (+ offset +heap-tuple-xmin-off+))))
            ;; VACUUM can freeze a committed xmin while our xmax still protects the TID.
            (unless (or (= xmin live-xmin)
                        (and (eq kind :header)
                             (>= xmin +first-normal-xid+)
                             (= live-xmin +frozen-xid+)
                             (= (xid32-of xid) (page-u32 page (+ offset +heap-tuple-xmax-off+)))))
              (ereport "XX001" "savepoint rollback lost its heap tuple version")))
          (ecase kind
            (:insert
             ;; Index entries stay valid physical pointers to a dead tuple.
             (let* ((cmin (page-u32 page (+ offset +heap-tuple-cid-off+)))
                    (stored (make-combo-command-id xid cmin cmin)))
               (page-set-u32 page (+ offset +heap-tuple-xmax-off+) (xid32-of xid))
               (page-set-u32 page (+ offset +heap-tuple-cid-off+) stored)
               (page-set-u16 page (+ offset +heap-tuple-infomask-off+)
                             (logior +heap-combo-cid+ +heap-xmin-invalid+
                                     (logandc2 (page-u16 page (+ offset +heap-tuple-infomask-off+))
                                               +heap-xmin-committed+)))))
            (:header
             (page-set-u32 page (+ offset +heap-tuple-xmax-off+) xmax)
             (page-set-u32 page (+ offset +heap-tuple-cid-off+) old-cid)
             (page-set-u16 page (+ offset +heap-tuple-infomask-off+) mask)
             (page-set-u32 page (+ offset +heap-tuple-ctid-block-off+) ctid-block)
             (page-set-u16 page (+ offset +heap-tuple-ctid-offnum-off+) ctid-offnum)))
          t)
      (ereport "XX001" "savepoint rollback lost its heap tuple"))))

(defun undo-heap-to-savepoint (checkpoint)
  "Replay the undo journal back to CHECKPOINT in reverse order, one locked page at a time."
  (let ((*heap-savepoint-undoing-p* t)
        (xid (backend-xid *backend*)))
    (loop until (eq (backend-heap-undo-log *backend*) checkpoint)
          do (let ((entry (first (backend-heap-undo-log *backend*))))
               (unless entry (error "savepoint checkpoint is outside the heap journal"))
               (undo-heap-savepoint-entry entry xid)
               (pop (backend-heap-undo-log *backend*)))))
  (values))
