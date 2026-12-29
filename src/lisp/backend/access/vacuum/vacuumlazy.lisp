;;;; vacuumlazy.lisp -- manual lazy heap and index cleanup.

(in-package #:pg)

(defconstant +vacuum-freeze-min-age+ 50000000)
(defconstant +vacuum-aggressive-freeze-age+ 150000000)
(defconstant +vacuum-max-dead-tids+ 8192)
(defconstant +vacuum-max-indexed-dead-tids+ 131072
  "Collect more dead TIDs to amortize a full scan of each index.
Check the threshold after the current heap page.")
(defconstant +vacuum-max-pages-per-batch+ 8192)

(defvar *vacuum-proposal-page* nil
  "Private workspace for page proposals in the current vacuum scan.")

(defvar *vacuum-compaction-page* nil
  "Private compaction workspace for the current vacuum scan.")

(defvar *vacuum-source-page* nil
  "Private read-only baseline on a clean cache miss during a vacuum scan.")

(defvar *vacuum-compare-page* nil
  "Independent clean-read buffer for comparing the current page with the baseline.")

(defvar *vacuum-visibility-page* nil
  "Private workspace for staging visibility-map changes during a heap scan.")

(defvar *vacuum-source-page-handle* nil
  "Reusable borrow handle for the current vacuum scan.")

(defvar *vacuum-compare-page-handle* nil
  "Independent borrow handle used while comparing with the source page.")

(defvar *vacuum-stop-requested-p* nil
  "When bound, test for a cooperative stop between durable maintenance steps.")

(defvar *vacuum-track-page-anchors-p* nil
  "Enable predecessor address tracking for the current maintenance scan.")

(defvar *vacuum-page-anchors* nil
  "Full-image WAL addresses and storage ownership for one heap scan.")

(defun vacuum-page-address (batch-start start end)
  (list batch-start start end *wal-storage-incarnation*
        *wal-insert-timeline* *wal-segment-namespace*))

(defun vacuum-make-page-anchor-observer (relfilenode)
  "Keep bounded main-fork addresses for RELFILENODE after durable publication."
  (when *vacuum-page-anchors*
    (let ((anchors *vacuum-page-anchors*)
          (outer *wal-maintenance-page-receipt-observer*))
      (lambda (batch-start start end keys &optional fingerprints)
        (let ((address (vacuum-page-address batch-start start end)))
          (loop for key in keys
                for fingerprint in fingerprints
                do (destructuring-bind (node fork block) key
                     (when (and (= node relfilenode) (eq fork :main))
                       (when (>= (hash-table-count anchors) +vacuum-max-pages-per-batch+)
                         (clrhash anchors))
                       (setf (gethash block anchors) (cons fingerprint address))))))
        (when outer (funcall outer batch-start start end keys fingerprints))))))

(defvar *vacuum-redo-candidates* nil
  "Scan-local dirty references paired with their compact edits and predecessors.")

(defvar *vacuum-redo-scratch* nil
  "Private page for round-trip verification of a proposed compact edit.")

(defconstant +vacuum-redo-action-buffer-size+
  (* 2 (floor (- +blcksz+ +size-of-page-header+) +size-of-item-id+))
  "Maximum bytes for one two-byte action per heap line pointer.")

(defvar *vacuum-redo-actions* nil
  "Private reusable action bytes copied into each accepted vacuum WAL payload.")

(defvar *vacuum-packed-receipts* nil
  "Pruned heap pages that can be reaped against the same full image.")

(defvar *vacuum-packed-actions* nil
  "Edit buffer for the single-pass prune and freeze path.")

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
  "Limit the active vacuum's compact redo candidates to its heap."
  (when *vacuum-redo-candidates*
    (lambda (node block reference)
      (when (= node relfilenode)
        (vacuum-qualified-redo-candidate block reference)))))

(defun vacuum-page-committed-anchor (block source)
  "Return the retained address that still owns SOURCE's exact page LSN."
  (when *vacuum-page-anchors*
    (let* ((evidence (gethash block *vacuum-page-anchors*))
           (address (cdr evidence)))
      (when (and (vacuum-page-address-current-p address)
                 (= (third address) (page-u64 source +pd-lsn-off+))
                 (= (car evidence) (wal-crc32 source)))
        (values address (car evidence))))))

(defvar *vacuum-dirty-page-watermark* nil
  "Active dirty-page count at which this scan may publish early.")

(defvar *vacuum-publication-countdown* nil
  "Accepted heap writes until this scan next rechecks dirty-page pressure.")

(defvar *vacuum-dirty-page-recycle-owner* nil
  "The single retirement pool retained by concurrent maintenance scans.")

(defun vacuum-commit-maintenance (&key dirty-page-watermark (recycle-page-capacity dirty-page-watermark))
  "Publish accepted edits and discard unused compact candidates.
RECYCLE-PAGE-CAPACITY can claim the shared recycle budget at a normal terminal."
  ;; Keep the private spares until this vacuum wins the global claim.
  (when (and recycle-page-capacity (null *vacuum-dirty-page-recycle-owner*))
    (let ((pool (make-array recycle-page-capacity :fill-pointer 0 :initial-element nil)))
      (sb-sys:without-interrupts
        (when (null (sb-ext:compare-and-swap
                     (symbol-value '*vacuum-dirty-page-recycle-owner*) nil pool))
          (setf *wal-dirty-page-recycle-pool* pool
                *wal-maintenance-page-event-pool* (cons 0 nil))))))
  (when (and (wal-commit-maintenance :dirty-page-watermark dirty-page-watermark)
             *vacuum-redo-candidates*)
    (clrhash *vacuum-redo-candidates*))
  (setf *vacuum-publication-countdown* *vacuum-dirty-page-watermark*)
  (values))

(defconstant +vacuum-stop-interval+ 64)

(defun stop-vacuum ()
  "Publish accepted edits after leaving any index admission mutex."
  (vacuum-commit-maintenance)
  (throw 'stop-autovacuum :stopped))

(defun check-vacuum-stop (&optional (visited-pages 0))
  "Publish accepted edits before a cooperative stop.
Poll every 64 heap blocks scanned, skipped or reaped, and after a rejected page."
  (when (and *vacuum-stop-requested-p*
             (zerop (mod visited-pages +vacuum-stop-interval+))
             (funcall *vacuum-stop-requested-p*))
    (stop-vacuum)))

(defmacro with-vacuum-page-retry ((page source-page relfilenode block &key (copy-source-p t)) &body body)
  "Re-read and recompute page proposals until BODY publishes or accepts one.

BODY runs with a private PAGE and SOURCE-PAGE baseline. With COPY-SOURCE-P
false, BODY must initialize PAGE before using it. Return non-NIL only
when its proposal is accepted; NIL discards all local work and retries. This
server uses copied pages and compare/publish; PostgreSQL C instead coordinates
page cleanup with buffer cleanup locks."
  (let ((relfilenode-value (gensym "RELFILENODE-"))
        (block-value (gensym "BLOCK-")))
    `(let* ((,relfilenode-value ,relfilenode)
            (,block-value ,block))
       (loop
         (check-for-interrupts)
         (when (with-buf-read-page
                   (,source-page ,relfilenode-value ,block-value :main *vacuum-source-page*
                                 *vacuum-source-page-handle*)
                 (unless ,source-page
                   (ereport "XX001" "heap page ~a disappeared during VACUUM" ,block-value))
                 (let ((,page ,(if copy-source-p
                                   `(if *vacuum-proposal-page*
                                        (replace *vacuum-proposal-page* ,source-page)
                                        (copy-seq ,source-page))
                                   '(or *vacuum-proposal-page* (make-page))))
                       (,relfilenode ,relfilenode-value)
                       (,block ,block-value))
                   ,@body))
           (return))
         (check-vacuum-stop)))))

(defun vacuum-packed-redo (node block source action-bytes indexed)
  "Each claimed tuple has a nonzero xmax. The successful packing pass
discarded all of them, so the actions also apply to the full predecessor."
  (multiple-value-bind (anchor crc) (wal-packed-vacuum-base node block source)
    (when anchor
      (let ((batch (wal-claim-anchor-batch anchor))
            (start (wal-claim-anchor-start anchor))
            (end (wal-claim-anchor-end anchor)))
        (values (vacuum-page-address batch start end)
                (wal-make-vacuum-redo batch start end crc t *vacuum-packed-actions* action-bytes)
                indexed)))))

(defun vacuum-reaped-redo (block source result)
  "Reap against the first pass's full image, never against compact WAL.
A concurrent change or a failed publication invalidates the first edit.
Keep each surviving LP_DEAD action when reaping a subset of the slots."
  (let* ((receipt (gethash block *vacuum-packed-receipts*))
         (end (and receipt (wal-vacuum-edit-end receipt))))
    (when (and end (<= end *wal-durable-lsn*) (= end (page-u64 source +pd-lsn-off+))
               (vacuum-page-address-current-p (wal-vacuum-edit-address receipt))
               (= (wal-u32 (wal-vacuum-edit-redo receipt) +wal-vacuum-result-crc-offset+) (wal-crc32 source)))
      (let ((redo (copy-seq (wal-vacuum-edit-redo receipt))))
        (wal-map-vacuum-actions
         redo +wal-vacuum-redo-header-size+ (length redo) (page-lp-count source)
         (lambda (slot operation index)
           (when (= operation +wal-vacuum-mark-dead+)
             (case (nth-value 1 (page-get-lp result slot))
               (#.+lp-unused+ (wal-set-vacuum-action redo index slot +wal-vacuum-mark-unused+))
               (#.+lp-dead+)
               (t (return-from vacuum-reaped-redo nil))))))
        (values (wal-vacuum-edit-address receipt) redo)))))

(defun vacuum-publication-redo (node block source page derived packed indexed reaped)
  "Qualify an edit under the WAL lock after validating the source page."
  (cond (packed (vacuum-packed-redo node block source packed indexed))
        ((and reaped *vacuum-packed-receipts*) (vacuum-reaped-redo block source page))
        (*vacuum-page-anchors*
         (multiple-value-bind (anchor source-crc) (vacuum-page-committed-anchor block source)
           (when anchor
             (destructuring-bind (batch-start start end &rest ownership) anchor
               (declare (ignore ownership))
               (values anchor (wal-encode-vacuum-page-redo
                               source page *vacuum-redo-scratch* node block
                               batch-start start end nil source-crc *vacuum-redo-actions*
                               *vacuum-compaction-page* derived))))))))

(defun try-vacuum-page-publication
    (relfilenode block source-page &key page write-page-p
                                     (visibility-status 0) derived-action-bytes compacted-p vm-known-clear-p
                                     packed-action-bytes reaped-p)
  "Publish a heap/VM edit only if SOURCE-PAGE is still the current page.

Heap and VM publication share one WAL batch.  The page content lock protects
the compare and publication from concurrent heap writers.
COMPACTED-P certifies that rebuilding this proposal cleared its free space.
VM-KNOWN-CLEAR-P means the scan already proved the block's VM bits are clear."
  (unless
      (with-heap-page-lock (relfilenode block)
        (with-visibilitymap-page-batch
            (relfilenode block (unless (and vm-known-clear-p (zerop visibility-status))
                                 visibility-status)
                         *vacuum-visibility-page*)
          (when (or (buf-clean-source-current-p *vacuum-source-page-handle*
                                                source-page relfilenode block :main)
                    (with-buf-read-page
                        (current-page relfilenode block :main
                                      *vacuum-compare-page* *vacuum-compare-page-handle*)
                      (and current-page
                           (or (eq current-page source-page)
                               (zerop (compare-octet-vector-to-span
                                       source-page current-page 0 (length current-page)))))))
            (when write-page-p
              (multiple-value-bind (anchor redo retain-p)
                  (when *vacuum-redo-candidates*
                    (vacuum-publication-redo relfilenode block source-page page derived-action-bytes
                                             packed-action-bytes (zerop visibility-status) reaped-p))
                (buf-write relfilenode block page :main nil t
                           (if (and compacted-p *wal-certified-page-gaps-p*)
                               (- (page-upper page) (page-lower page))
                               0))
                (when *vacuum-redo-candidates*
                  (if redo
                      (let ((key (wal-page-key relfilenode block)))
                        (setf (gethash block *vacuum-redo-candidates*)
                              (make-wal-vacuum-edit :key key :address anchor :redo redo
                                                    :reference (sb-ext:make-weak-pointer
                                                                (gethash key *wal-page-batch*))
                                                    :retain-for-reap-p retain-p)))
                      (remhash block *vacuum-redo-candidates*)))))
            t)))
    (return-from try-vacuum-page-publication nil))
  (when (and write-page-p *vacuum-publication-countdown*
             (zerop (decf *vacuum-publication-countdown*)))
    (vacuum-commit-maintenance :dirty-page-watermark *vacuum-dirty-page-watermark*))
  t)

(defun vacuum-normalized-xmin (raw-xmin xmin freeze-cutoff)
  "Return the frozen XMIN value when its committed XID is past the cutoff."
  (if (and (>= raw-xmin +first-normal-xid+)
           (< xmin freeze-cutoff)
           (xid-committed-p xmin))
      +frozen-xid+
      xmin))

(defun vacuum-normalized-xmax (raw-xmax xmax)
  "Return invalid XMAX for an aborted deleting transaction."
  (if (and (not (zerop raw-xmax))
           (xid-aborted-p xmax))
      +invalid-xid+
      xmax))

(defmacro vacuum-normalize-tuple-xids
    (page offset raw-xmin xmin raw-xmax xmax freeze-cutoff changed-p)
  "Normalize tuple XIDs and their local copies.

All arguments are lexical variables; CHANGED-P is set on an update."
  (let ((normalized-xmin (gensym "NORMALIZED-XMIN-"))
        (normalized-xmax (gensym "NORMALIZED-XMAX-")))
    `(let ((,normalized-xmin
             (vacuum-normalized-xmin ,raw-xmin ,xmin ,freeze-cutoff))
           (,normalized-xmax
             (vacuum-normalized-xmax ,raw-xmax ,xmax)))
       (unless (= ,normalized-xmin ,xmin)
         (page-set-u32 ,page (+ ,offset +heap-tuple-xmin-off+)
                       ,normalized-xmin)
         (setf ,raw-xmin ,normalized-xmin
               ,xmin ,normalized-xmin
               ,changed-p t))
       (unless (= ,normalized-xmax ,xmax)
         (page-set-u32 ,page (+ ,offset +heap-tuple-xmax-off+)
                       ,normalized-xmax)
         (setf ,raw-xmax ,normalized-xmax
               ,xmax ,normalized-xmax
               ,changed-p t)))))

(declaim (inline check-vacuum-tuple-header vacuum-tuple-xids))

(defun check-vacuum-tuple-header (length)
  (when (< length +size-of-heap-tuple-header+)
    (ereport "XX001" "heap tuple header is truncated")))

(defun vacuum-tuple-xids (page offset length)
  "Validate the tuple header before reading the raw and epoch-expanded XIDs."
  (check-vacuum-tuple-header length)
  (let ((raw-xmin (page-u32 page (+ offset +heap-tuple-xmin-off+)))
        (raw-xmax (page-u32 page (+ offset +heap-tuple-xmax-off+)))
        (reference *next-xid*))
    ;; Both raw values already identify their full XIDs before the first wrap.
    (if (typep reference '(unsigned-byte 32))
        (values raw-xmin raw-xmin raw-xmax raw-xmax)
        (values raw-xmin (full-xid-from-32 raw-xmin reference)
                raw-xmax (full-xid-from-32 raw-xmax reference)))))

(defun heap-page-dead-tuple-estimate (page accounting-xmin)
  "Count dead versions on a borrowed heap page that may contain invisible tuples."
  (when (null page) (return-from heap-page-dead-tuple-estimate 0))
  (loop for slot from 1 to (page-lp-count page)
        count (multiple-value-bind (offset flags length) (page-get-lp page slot)
                (case flags
                  (#.+lp-dead+ t)
                  (#.+lp-normal+
                   (check-vacuum-tuple-header length)
                   (let ((xmin (full-xid-from-32
                                (page-u32 page (+ offset +heap-tuple-xmin-off+)))))
                     ;; Live abort counters include inserts made after recovery.
                     (and (< xmin accounting-xmin)
                          (tuple-prunable-p
                           xmin
                           (full-xid-from-32 (page-u32 page (+ offset +heap-tuple-xmax-off+)))
                           accounting-xmin))))))))

(defun vacuum-tuple-visibility-status (raw-xmin xmin raw-xmax xmax oldest-xmin)
  "Return the visibility bits justified by a normalized, surviving tuple."
  (let ((frozen (or (= xmin +bootstrap-xid+) (= xmin +frozen-xid+))))
    (cond
      ((not (and (or frozen
                     (and (>= raw-xmin +first-normal-xid+)
                          (< xmin oldest-xmin)
                          (xid-committed-p xmin)))
                 (or (zerop raw-xmax) (xid-aborted-p xmax))))
       0)
      ((and frozen (zerop raw-xmax))
       (logior +vm-all-visible-bit+ +vm-all-frozen-bit+))
      (t +vm-all-visible-bit+))))

(defun vacuum-freeze-compacted-page (page status)
  "Freeze survivors when compaction already requires a full image.
As in heap_page_prune_and_freeze, do this only if every survivor can
be frozen. STATUS is the intersection of VACUUM-TUPLE-VISIBILITY-STATUS
over this private proposal. Thus each normal inserter committed before
OldestXmin and any remaining deleter aborted. No CLOG recheck is needed.
Compact redo actions cannot describe these additional changes."
  (declare (inline page-u32 page-set-u32) (optimize (speed 3)))
  (when (and (= status +vm-all-visible-bit+) (null *vacuum-redo-actions*))
    (do-page-items (page slot off flags len)
      (declare (ignore len))
      (when (= flags +lp-normal+)
        (when (>= (page-u32 page (+ off +heap-tuple-xmin-off+)) +first-normal-xid+)
          (page-set-u32 page (+ off +heap-tuple-xmin-off+) +frozen-xid+))
        (page-set-u32 page (+ off +heap-tuple-xmax-off+) +invalid-xid+)))
    (setf status (logior status +vm-all-frozen-bit+)))
  status)

(defun vacuum-visible-inserter-p (raw-xmin xmin oldest-xmin freeze-cutoff)
  "Check a normal insert without a deleter that can stay unfrozen."
  (and (>= raw-xmin +first-normal-xid+)
       (< xmin oldest-xmin)
       (>= xmin freeze-cutoff)
       (xid-committed-p xmin)))

(defun vacuum-pack-visible-survivors (source page oldest-xmin indexed)
  "Pack old committed rows, preserving reusable slots from earlier pruning.
Return the number removed, indexed offsets, live count and action bytes. NIL requires
the general scan. Unlike PAGE-COMPACT, classify and freeze each survivor
as it moves, without first copying the source or making a second pass."
  (declare (type (simple-array (unsigned-byte 8) (*)) source page)
           (optimize (speed 3)) (inline maxalign page-u32 page-set-u32 page-set-lp))
  (let ((upper +blcksz+) (xmin-cache nil) (xmax-cache nil)
                         (live 0) (removed 0) (offsets nil)
                         (actions *vacuum-packed-actions*) (used 0))
    (declare (type fixnum upper live removed used)
             (type (or null (simple-array (unsigned-byte 8) (*))) actions))
    (fill page 0)
    (initialize-compacted-page-header source page (page-lp-count source))
    (do-page-items (source slot off flags len)
      (declare (type (unsigned-byte 15) off len) (type (unsigned-byte 2) flags))
      ;; As in PAGE-COMPACT, the cleared line pointer already encodes LP_UNUSED.
      (unless (= flags +lp-unused+)
        (unless (= flags +lp-normal+) (return-from vacuum-pack-visible-survivors nil))
        (multiple-value-bind (raw-xmin xmin raw-xmax xmax) (vacuum-tuple-xids source off len)
          (cond
            ((zerop raw-xmax)
             (unless (or (= raw-xmin +frozen-xid+) (eql xmin xmin-cache)
                         (and (>= raw-xmin +first-normal-xid+) (< xmin oldest-xmin)
                              (xid-committed-p xmin) (setf xmin-cache xmin)))
               (return-from vacuum-pack-visible-survivors nil))
             (when (and actions (/= raw-xmin +frozen-xid+))
               (setf used (wal-set-vacuum-action actions used slot +wal-vacuum-freeze-xmin+)))
             (incf live)
             (setf upper (copy-normal-page-item source page slot off len upper))
             (page-set-u32 page (+ upper +heap-tuple-xmin-off+) +frozen-xid+))
            ((or (eql xmax xmax-cache)
                 (and (< xmax oldest-xmin) (xid-committed-p xmax) (setf xmax-cache xmax)))
             (when actions
               (setf used (wal-set-vacuum-action actions used slot
                                                 (if indexed +wal-vacuum-mark-dead+ +wal-vacuum-mark-unused+))))
             (incf removed)
             (when indexed
               (page-set-lp page slot 0 +lp-dead+ 0)
               (setf offsets (btree-vacuum-add-block-offset offsets slot))))
            (t (return-from vacuum-pack-visible-survivors nil))))))
    (when (plusp removed)
      (setf (page-upper page) upper)
      (values removed offsets live (and actions used)))))

(defun vacuum-scan-page-proposal (page oldest-xmin freeze-cutoff accounting-xmin unindexed-fsm count-live-p)
  "Classify and normalize a private page, compacting it when pruning requires it."
  (declare (inline page-u32 page-set-u32) (optimize (speed 3)))
  (let ((dead-offsets nil)
        (dead-count 0)
        (retained-dead 0)
        (live 0)
        (reclaimed 0)
        (changed nil)
        (indexed-pruned-p nil)
        (freezable-xmin nil)
        (visible-xmin nil)
        (status (logior +vm-all-visible-bit+ +vm-all-frozen-bit+)))
    (do-page-items (page offnum off flags len)
      (case flags
        (#.+lp-dead+
         (if unindexed-fsm
             (progn (page-mark-unused page offnum) (incf reclaimed))
             (progn
               (setf dead-offsets (btree-vacuum-add-block-offset dead-offsets offnum))
               (incf dead-count))))
        (#.+lp-normal+
         (multiple-value-bind (raw-xmin xmin raw-xmax xmax)
             (vacuum-tuple-xids page off len)
           (cond
             ;; Reuse only a completed freeze from this page and cutoff.
             ;; A surviving tuple with no deleter then contributes both VM bits.
             ((and (zerop raw-xmax) (eql xmin freezable-xmin))
              (page-set-u32 page (+ off +heap-tuple-xmin-off+) +frozen-xid+)
              (setf changed t)
              (when count-live-p (incf live)))
             ;; This page already lost its all-frozen bit for this
             ;; committed inserter. A new xmax still needs a full check.
             ((and (zerop raw-xmax) (eql xmin visible-xmin))
              (when count-live-p (incf live)))
             ;; A committed insert with no deleter needs just one
             ;; visibility decision, even when each row has a new XID.
             ((and (zerop raw-xmax) (vacuum-visible-inserter-p raw-xmin xmin oldest-xmin freeze-cutoff))
              (setf visible-xmin xmin
                    status (logand status +vm-all-visible-bit+))
              (when count-live-p (incf live)))
             ((tuple-prunable-p xmin xmax oldest-xmin)
              (if unindexed-fsm
                  (progn (page-mark-unused page offnum) (incf reclaimed))
                  (progn
                    (page-mark-dead page offnum)
                    (setf changed t indexed-pruned-p t)
                    (setf dead-offsets
                          (btree-vacuum-add-block-offset dead-offsets offnum))
                    (incf dead-count))))
             (t
              (when (and accounting-xmin
                         (or (>= xmin oldest-xmin) (>= xmax oldest-xmin))
                         (tuple-prunable-p xmin xmax accounting-xmin))
                (incf retained-dead))
              (when (and count-live-p (xid-committed-p xmin)
                         (or (zerop raw-xmax) (not (xid-committed-p xmax))))
                (incf live))
              (let ((original xmin))
                (vacuum-normalize-tuple-xids
                 page off raw-xmin xmin raw-xmax xmax freeze-cutoff changed)
                (unless (= original xmin) (setf freezable-xmin original)))
              (when (and (plusp status) (or (null dead-offsets) (null *vacuum-redo-actions*)))
                (let ((bits (vacuum-tuple-visibility-status
                             raw-xmin xmin raw-xmax xmax oldest-xmin)))
                  (when (and (zerop raw-xmax) (= bits +vm-all-visible-bit+))
                    (setf visible-xmin xmin))
                  (setf status (logand status bits))))))))))
    (let* ((compacted-p (or (plusp reclaimed)
                            (and indexed-pruned-p (null *vacuum-redo-actions*))))
           (write-page-p (or changed compacted-p))
           (survivors (if compacted-p
                          (progn
                            (page-compact page *vacuum-compaction-page*)
                            (vacuum-freeze-compacted-page page status))
                          status)))
      (values dead-offsets retained-dead reclaimed survivors live dead-count write-page-p compacted-p))))

(defvar *vacuum-claim-range* nil
  "Inclusive claim LSN bounds for this relation at scan start.")

(defun vacuum-page-may-have-claims-p (source)
  (let ((range *vacuum-claim-range*))
    (and range (<= (car range) (page-u64 source +pd-lsn-off+) (cdr range)))))

(defun heap-vacuum-scan-page (relfilenode block oldest-xmin freeze-cutoff accounting-xmin unindexed-fsm
                              old-status &optional count-live-p survey-range-function vm-known-clear-p try-pack-p)
  "Freeze surviving tuples and collect dead offsets, or reclaim them without indexes.
The first value is the block's packed offsets and the eighth is their count.

Pages with dead index references stay non-visible until the slots are reaped. If a concurrent writer changes
the page, discard the proposal and rescan. Survey the borrowed source only on the first attempt."
  (let ((free-space nil))
    (multiple-value-prog1
        (block scan
          (with-vacuum-page-retry (page source-page relfilenode block :copy-source-p nil)
            (when survey-range-function
              (funcall survey-range-function block (1+ block) old-status source-page)
              (setf survey-range-function nil))
            (multiple-value-bind (dead-offsets retained-dead reclaimed survivor-status live dead-count write-page-p compacted-p packed-action-bytes)
                (block proposal
                  (when (and (zerop old-status) (null *vacuum-redo-actions*)
                             (typep source-page '(simple-array (unsigned-byte 8) (*)))
                             (or try-pack-p (vacuum-page-may-have-claims-p source-page)))
                    (multiple-value-bind (removed offsets survivors used)
                        (vacuum-pack-visible-survivors source-page page oldest-xmin (not unindexed-fsm))
                      (when removed
                        (return-from proposal
                          (values offsets 0 (if offsets 0 removed)
                                  (logior +vm-all-visible-bit+ +vm-all-frozen-bit+)
                                  (if count-live-p survivors 0) (if offsets removed 0) t t used)))))
                  (replace page source-page)
                  (vacuum-scan-page-proposal page oldest-xmin freeze-cutoff accounting-xmin unindexed-fsm count-live-p))
              ;; Pending index references prevent publication of either VM bit.
              (let* ((vm-status (if dead-offsets 0 survivor-status))
                     (modified (or write-page-p (/= old-status vm-status))))
                (when (or (not modified)
                          (try-vacuum-page-publication
                           relfilenode block source-page :page page :write-page-p write-page-p
                           :visibility-status vm-status
                           :vm-known-clear-p vm-known-clear-p
                           :packed-action-bytes packed-action-bytes :compacted-p compacted-p))
                  (when (plusp reclaimed)
                    (setf free-space (heap-page-insert-capacity page)))
                  (return-from scan
                    (values dead-offsets modified retained-dead reclaimed vm-status live
                            (and count-live-p (zerop (page-upper source-page)))
                            dead-count write-page-p)))))))
      ;; FSM updates are advisory and stay outside WAL/page locks.
      (when free-space (heap-fsm-record-page unindexed-fsm block free-space)))))

(declaim (inline vacuum-freeze-surviving-tuple))

(defun vacuum-freeze-surviving-tuple (page offset length oldest-xmin freeze-cutoff status changed)
  "Normalize one surviving tuple and update the page's cumulative visibility."
  (multiple-value-bind (raw-xmin xmin raw-xmax xmax)
      (vacuum-tuple-xids page offset length)
    ;; The prune pass normally froze these survivors already. Such a tuple
    ;; contributes both visibility bits and requires no further normalization.
    (unless (and (= xmin +frozen-xid+) (zerop raw-xmax))
      (vacuum-normalize-tuple-xids page offset raw-xmin xmin raw-xmax xmax freeze-cutoff changed)
      (when (plusp status)
        (setf status (logand status
                             (vacuum-tuple-visibility-status raw-xmin xmin raw-xmax xmax oldest-xmin)))))
    (values status changed)))

(defun vacuum-freeze-page-visibility (page oldest-xmin freeze-cutoff)
  "Normalize surviving tuples and return the page's visibility bits and change flag."
  (let ((status (logior +vm-all-visible-bit+ +vm-all-frozen-bit+))
        (tuple-changed nil))
    (loop for offnum from 1 to (page-lp-count page)
          do (multiple-value-bind (off flags len) (page-get-lp page offnum)
               (case flags
                 (#.+lp-dead+ (setf status 0))
                 (#.+lp-normal+
                  (multiple-value-setq (status tuple-changed)
                    (vacuum-freeze-surviving-tuple
                     page off len oldest-xmin freeze-cutoff status tuple-changed))))))
    (values status tuple-changed)))

(declaim (inline vacuum-prepare-reaped-page))

(defun vacuum-prepare-reaped-page (source page block reaped action-bytes oldest-xmin freeze-cutoff)
  "Prepare PAGE and return visibility status, normalization, and derived action bytes.
The third value is present only when replay built PAGE from this exact SOURCE.
Publication must still confirm that the predecessor and the proposal are current."
  (if (and action-bytes (vacuum-page-address-current-p
                         (cdr (gethash block *vacuum-page-anchors*))))
      (multiple-value-bind (status normalized)
          (vacuum-freeze-page-visibility page oldest-xmin freeze-cutoff)
        (if normalized
            (progn
              (page-compact page *vacuum-compaction-page*)
              (values status normalized nil))
            (progn
              (wal-apply-vacuum-page-actions source page *vacuum-redo-actions* 0 action-bytes t
                                             *vacuum-compaction-page*)
              (values status nil
                      (and (/= (page-upper source) (page-upper page)) action-bytes)))))
      (progn
        (when reaped (page-compact page *vacuum-compaction-page*))
        (vacuum-freeze-page-visibility page oldest-xmin freeze-cutoff))))

(defun vacuum-source-has-reapable-tid-p (source offsets)
  "Check that at least one requested offset still points to an LP_DEAD slot."
  (let ((slots (page-lp-count source)))
    (map-btree-vacuum-block-offsets
     (lambda (offnum)
       (when (and (<= 1 offnum slots)
                  (= (nth-value 1 (page-get-lp source offnum)) +lp-dead+))
         (return-from vacuum-source-has-reapable-tid-p t)))
     offsets))
  nil)

(defun vacuum-build-reaped-page (source page offsets oldest-xmin freeze-cutoff)
  "Build a compact proposal in the private PAGE, keeping SOURCE read-only.
OFFSETS is this block's entry, so the walk avoids a store lookup for each dead slot."
  (declare (type (simple-array (unsigned-byte 8) (*)) source page)
           (optimize (speed 3)) (inline maxalign page-u32 page-set-u32 page-set-lp))
  (let ((upper +blcksz+)
        (status (logior +vm-all-visible-bit+ +vm-all-frozen-bit+))
        (normalized nil)
        (bits-p (simple-bit-vector-p offsets)))
    (declare (type fixnum upper status))
    (fill page 0)
    (initialize-compacted-page-header source page (page-lp-count source))
    (do-page-items (source slot off flags len)
      (declare (type (unsigned-byte 15) off len) (type (unsigned-byte 2) flags))
      (cond
        ((= flags +lp-normal+)
         (setf upper (copy-normal-page-item source page slot off len upper))
         (multiple-value-setq (status normalized)
           (vacuum-freeze-surviving-tuple page upper len oldest-xmin freeze-cutoff status normalized)))
        ((= flags +lp-dead+)
         (unless (if bits-p
                     (and (< slot (length offsets)) (= (sbit offsets slot) 1))
                     (btree-vacuum-inline-offset-p offsets slot))
           (page-set-lp page slot 0 flags 0)
           (setf status 0)))
        ((/= flags +lp-unused+) (page-set-lp page slot 0 flags 0))))
    (setf (page-upper page) upper)
    (values status normalized)))
(defun vacuum-reap-page-proposal (source-page page block offsets oldest-xmin freeze-cutoff)
  "Prepare PAGE and return visibility status, normalization, WAL actions and whether slots were reaped."
  (cond
    ((and (null *vacuum-redo-actions*)
          (vacuum-source-has-reapable-tid-p source-page offsets))
     (multiple-value-bind (status normalized)
         (vacuum-build-reaped-page source-page page offsets oldest-xmin freeze-cutoff)
       (let ((bits (vacuum-freeze-compacted-page page status)))
         (values bits (or normalized (/= bits status)) nil t))))
    (t
     ;; Compact WAL actions and pages with no requested LP_DEAD slots
     ;; need the existing proposal path.
     (replace page source-page)
     (let ((reaped nil)
           (action-bytes (when (and *vacuum-redo-actions*
                                    (typep offsets 'simple-bit-vector))
                           0))
           (slots (page-lp-count page)))
       (map-btree-vacuum-block-offsets
        (lambda (offnum)
          (when (and (<= 1 offnum slots)
                     (= (nth-value 1 (page-get-lp page offnum)) +lp-dead+))
            (page-mark-unused page offnum)
            (setf reaped t)
            (when action-bytes
              (setf action-bytes (wal-set-vacuum-action *vacuum-redo-actions* action-bytes
                                                        offnum +wal-vacuum-mark-unused+)))))
        offsets)
       (multiple-value-bind (status normalized derived)
           (vacuum-prepare-reaped-page source-page page block reaped (and reaped action-bytes)
                                       oldest-xmin freeze-cutoff)
         (values status normalized derived reaped))))))

(defun heap-vacuum-remove-dead-tids (relfilenode blocks dead fsm oldest-xmin freeze-cutoff)
  "Reap indexed LP_DEAD slots in heap block order using the index cleanup store.
Read ahead only within a consecutive run of affected heap blocks."
  ;; BLOCKS is ascending. The zero limit makes the first block set its run bound.
  (let* ((read-window (when (and *vacuum-source-page* (cdr blocks))
                        (make-smgr-read-window *vacuum-source-page* 0)))
         (*smgr-read-window* read-window)
         (visible-pages 0)
         (frozen-pages 0))
    (loop with table = (btree-vacuum-tid-blocks-table dead)
          for tail on blocks
          for block = (car tail)
          for visited-pages from 0
          for offsets = (gethash block table)
          do (check-vacuum-stop visited-pages)
             (when (and read-window (>= block (smgr-read-window-block-limit read-window)))
               (setf (smgr-read-window-block-limit read-window)
                     (loop with run-end = (1+ block)
                           for next in (cdr tail)
                           while (= next run-end)
                           do (incf run-end)
                           finally (return run-end))))
             (let ((free-space nil))
               (with-vacuum-page-retry (page source-page relfilenode block :copy-source-p nil)
                 (multiple-value-bind (status normalized derived-action-bytes reaped)
                     (vacuum-reap-page-proposal source-page page block offsets oldest-xmin freeze-cutoff)
                   (let ((changed (or reaped normalized)))
                     (when (or (and (not changed)
                                    (= status (visibilitymap-status relfilenode block)))
                               (try-vacuum-page-publication
                                relfilenode block source-page
                                :page page :write-page-p changed :visibility-status status
                                :derived-action-bytes derived-action-bytes
                                :compacted-p reaped :reaped-p (and reaped (not normalized))))
                       (when reaped
                         (setf free-space (heap-page-insert-capacity page)))
                       (when (logtest +vm-all-visible-bit+ status) (incf visible-pages))
                       (when (logtest +vm-all-frozen-bit+ status) (incf frozen-pages))
                       t))))
               ;; FSM entries are advisory and stay outside WAL/page locks.
               (when free-space
                 (heap-fsm-record-page fsm block free-space))))
    (values frozen-pages visible-pages)))

(defun heap-vacuum-finish-batch (relfilenode indexes blocks dead fsm oldest-xmin freeze-cutoff report-phase)
  (declare (dynamic-extent report-phase))
  ;; LP_DEAD is durable before index cleanup. Heap slots become reusable only
  ;; after every index's deletion WAL has reached its maintenance terminal.
  ;; Retired heap pages can supply replacement buffers for index cleanup.
  (vacuum-commit-maintenance
   :recycle-page-capacity (and blocks indexes *vacuum-dirty-page-watermark*))
  (when blocks
    (when report-phase (funcall report-phase :vacuum-indexes))
    (wal-test-pause :after-vacuum-dead-tids)
    (loop for index in indexes
          for index-number from 0
          do (when (eq :stopped
                       (index-vacuum-delete-from-store index dead *vacuum-stop-requested-p*
                                                       *vacuum-dirty-page-watermark*))
               (throw 'stop-autovacuum :stopped))
             (when (zerop index-number)
               (wal-test-pause :after-vacuum-index-cleanup)))
    ;; At this boundary every index deletion is durable, but heap line pointers
    ;; are still LP_DEAD and cannot yet be reused by an INSERT.
    (when report-phase (funcall report-phase :vacuum-heap))
    (wal-test-pause :after-vacuum-indexes-before-reuse)
    (return-from heap-vacuum-finish-batch
      (multiple-value-prog1
          (heap-vacuum-remove-dead-tids relfilenode (nreverse blocks) dead
                                        fsm oldest-xmin freeze-cutoff)
        (vacuum-commit-maintenance)
        (when *vacuum-packed-receipts* (clrhash *vacuum-packed-receipts*)))))
  (values 0 0))

(defvar *vacuum-progress-function* nil
  "When bound, receives phase transitions and counts from durable lazy-vacuum batches.")

(defun report-vacuum-progress (phase node scanned total horizon cutoff reclaimed)
  (when *vacuum-progress-function*
    (funcall *vacuum-progress-function* phase node scanned total horizon cutoff reclaimed)))

(defun call-with-heap-vacuum-workspace (relfilenode function)
  "Keep page workspaces and WAL recycling private to one heap scan."
  (declare (dynamic-extent function))
  (let* ((*vacuum-page-anchors* (when *vacuum-track-page-anchors-p* (make-hash-table :test #'eql)))
         (*wal-maintenance-page-receipt-observer*
           (or (vacuum-make-page-anchor-observer relfilenode) *wal-maintenance-page-receipt-observer*))
         (*vacuum-claim-range* (when (and *wal-ready* (not *vacuum-track-page-anchors-p*))
                                 (wal-prune-source-range relfilenode)))
         (*vacuum-packed-receipts* (when *vacuum-claim-range* (make-hash-table :test #'eql)))
         (*vacuum-packed-actions* (when *vacuum-packed-receipts*
                                    (make-array +vacuum-redo-action-buffer-size+ :element-type '(unsigned-byte 8))))
         (*vacuum-redo-candidates* (when (or *vacuum-page-anchors* *vacuum-packed-receipts*)
                                     (make-hash-table :test #'eql)))
         (*vacuum-redo-scratch* (when *vacuum-page-anchors* (make-page)))
         (*vacuum-redo-actions* (when *vacuum-page-anchors*
                                  (make-array +vacuum-redo-action-buffer-size+ :element-type '(unsigned-byte 8))))
         (*wal-maintenance-redo-candidate-function*
           (vacuum-make-redo-candidate-function relfilenode))
         (*vacuum-dirty-page-watermark*
           (when (plusp *wal-dirty-resident-limit-pages*)
             ;; Reserve headroom for metadata and keep the target below one full maintenance record.
             (max 1 (floor (* 3 (min +wal-max-page-images-per-record+ *wal-dirty-resident-limit-pages*)) 4))))
         (*vacuum-publication-countdown* *vacuum-dirty-page-watermark*)
         (*wal-page-batch-scratch*
           (cons (make-wal-page-map 4) (make-wal-page-map 4)))
         ;; VM edits replace a shared version while staging its successor.
         ;; Two retired vectors let this vacuum reuse those copies even
         ;; when the dirty count stays below the publication watermark.
         (*wal-dirty-page-recycle-pool*
           (when *vacuum-dirty-page-watermark*
             (make-array 2 :fill-pointer 0 :initial-element nil)))
         (*wal-maintenance-page-event-pool* nil)
         (*wal-maintenance-page-write-scratch* (list nil))
         (*clog-terminal-status-cache* (make-clog-terminal-status-cache))
         (*vacuum-source-page* (make-page))
         (*vacuum-compare-page* (make-page))
         (*vacuum-visibility-page* (make-page))
         (*vacuum-source-page-handle* (make-buf-page-handle))
         (*vacuum-compare-page-handle* (make-buf-page-handle))
         (*vacuum-proposal-page* (make-page))
         (*vacuum-compaction-page* (make-page))
         (*smgr-visibility-probe* (make-smgr-visibility-probe relfilenode)))
    (sb-sys:without-interrupts
      (unwind-protect
           (sb-sys:with-local-interrupts (funcall function))
        (when *wal-dirty-page-recycle-pool*
          (sb-ext:compare-and-swap (symbol-value '*vacuum-dirty-page-recycle-owner*)
                                   *wal-dirty-page-recycle-pool* nil))))))

(defun vacuum-first-unmapped-heap-block (relfilenode nblocks)
  "Return the first heap block beyond the current visibility map extent.
Return NIL for fully covered relations or short scans that skip the shortcut."
  (when (>= nblocks 4)
    (let ((covered (* (buf-nblocks relfilenode :visibility) +vm-heap-blocks-per-page+)))
      (when (< covered nblocks) covered))))

(defun vacuum-visibility-run (node start end skip-mask)
  "Return the sampled status and, for skippable pages, the end of the run.
A dirty tail need not force a map lookup for each preceding page.
Stop at a change of status to keep frozen counts and the recovery
survey exact. NIL END requests one page, as required by page hooks."
  ;; The outer loop polls by block number. Never step over its next poll.
  (when (and end *vacuum-stop-requested-p*)
    (setf end (min end (+ start (- +vacuum-stop-interval+ (mod start +vacuum-stop-interval+))))))
  (cond
    ((and end (visibilitymap-range-all-frozen-p node start end))
     (values (logior +vm-all-visible-bit+ +vm-all-frozen-bit+) end))
    ((and end (logtest +vm-all-visible-bit+ skip-mask))
     (let ((first nil))
       (map-visibilitymap-range
        node start end
        (lambda (block status)
          (cond
            ((= block start)
             (unless (logtest status skip-mask) (return-from vacuum-visibility-run status))
             (setf first status))
            ((/= status first) (return-from vacuum-visibility-run (values first block))))))
       (values first end)))
    (t
     (let ((status (visibilitymap-status node start)))
       (values status (when (logtest status skip-mask) (1+ start)))))))

(defun vacuum-page-skip-mask (relfrozenxid freeze-cutoff count-live-p prior-density-p)
  "An all-visible page needs no pruning. Skip it only when the catalog rules
out every XMIN below the freeze cutoff and a live count, if requested, can
estimate the skipped tuples from a previous measurement."
  (if (and relfrozenxid (<= freeze-cutoff relfrozenxid)
           (or (not count-live-p) prior-density-p))
      (logior +vm-all-visible-bit+ +vm-all-frozen-bit+)
      +vm-all-frozen-bit+))

(defun vacuum-publish-visibility-batch (publish pages frozen visible scanned live new-pages)
  "Try the final visibility-only batch before reporting the scan complete.
A successful publication ends the batch of map images with the catalog record.
On a preflight error, flush accepted edits before propagating the failure.
The catalog fence fail-stops after insertion begins and must never be retried."
  (check-vacuum-stop)
  (let ((returned nil))
    (unwind-protect
         (multiple-value-prog1
             (funcall publish pages frozen visible scanned live new-pages)
           (setf returned t))
      (unless (or returned *wal-poisoned*)
        (vacuum-commit-maintenance)))))

(defun heap-vacuum-relation-locked (relfilenode indexes oldest-xmin freeze-cutoff
                                    &key survey-range-function after-page-function after-batch-function
                                      accounting-xmin count-live-p relfrozenxid prior-density-p try-publish-visibility)
  "Lazy-vacuum a locked heap and its indexes, supplied as descriptors or B-tree nodes.
SURVEY-RANGE-FUNCTION receives [START, END),
sampled visibility bits, and a read-only source valid during the call, or NIL for a skipped range."
  (call-with-heap-vacuum-workspace
   relfilenode
   (lambda ()
     (let* ((fsm (heap-fsm-for-relation relfilenode))
            (unindexed-fsm (unless indexes fsm))
            (next-pack-block -1)
            (skip-mask (vacuum-page-skip-mask relfrozenxid freeze-cutoff count-live-p prior-density-p))
            (nblocks (buf-nblocks relfilenode))
            ;; The scan visits each block once under the relation maintenance
            ;; lock. Row writers only clear bits, and any map page created
            ;; during this scan has clear bits for heap blocks still ahead.
            ;; A per-page hook may change the map for a future block.
            (first-known-clear-block (unless after-page-function
                                       (vacuum-first-unmapped-heap-block relfilenode nblocks)))
            (*smgr-read-window* (when (>= nblocks 4) (make-smgr-read-window *vacuum-source-page* nblocks t)))
            (pending-blocks nil)
            (pending-store nil)
            (pending-count 0)
            (reclaimed 0)
            (retained-dead 0)
            (pages-in-batch 0)
            (batch-dirty nil)
            (all-frozen-pages 0)
            (all-visible-pages 0)
            (scanned-pages 0)
            (scanned-new-pages 0)
            (live-tuples 0))
       (flet ((finish-batch (scanned)
                (when (and batch-dirty
                           (not (and try-publish-visibility (= scanned nblocks)
                                     (vacuum-publish-visibility-batch
                                      try-publish-visibility nblocks all-frozen-pages all-visible-pages
                                      scanned-pages live-tuples scanned-new-pages))))
                  (multiple-value-bind (frozen visible)
                      (heap-vacuum-finish-batch relfilenode indexes pending-blocks
                                                pending-store fsm oldest-xmin freeze-cutoff
                                                (when *vacuum-progress-function*
                                                  (lambda (phase)
                                                    (report-vacuum-progress phase relfilenode scanned nblocks
                                                                            oldest-xmin freeze-cutoff 0))))
                    (incf all-frozen-pages frozen)
                    (incf all-visible-pages visible)
                    (incf reclaimed pending-count)))
                (when (plusp pages-in-batch)
                  (report-vacuum-progress :scan-heap relfilenode scanned nblocks
                                          oldest-xmin freeze-cutoff pending-count)
                  (when after-batch-function
                    (funcall after-batch-function)
                    (when (and first-known-clear-block (< scanned nblocks))
                      (setf first-known-clear-block
                            (vacuum-first-unmapped-heap-block relfilenode nblocks)))))))
         (report-vacuum-progress :scan-heap relfilenode 0 nblocks oldest-xmin freeze-cutoff 0)
         (loop for block from 0 below nblocks
               do (check-for-interrupts)
                  (check-vacuum-stop block)
                  (let* ((vm-known-clear-p (and first-known-clear-block
                                                (>= block first-known-clear-block)))
                         ;; Probe a long run once per C SKIP_PAGES_THRESHOLD.
                         ;; An early finish must still respect the batch limit.
                         (limit (when (and (null after-page-function) (zerop (mod pages-in-batch 32)))
                                  (min nblocks (+ block (- +vacuum-max-pages-per-batch+ pages-in-batch))))))
                    (multiple-value-bind (status end)
                        (if vm-known-clear-p 0 (vacuum-visibility-run relfilenode block limit skip-mask))
                      (if end
                          (progn
                            (when survey-range-function
                              (funcall survey-range-function block end status nil))
                            (when (= end nblocks) (check-vacuum-stop)))
                          (multiple-value-bind
                                (offsets changed retained reclaimed-now new-status live new-page-p dead-count heap-write-p)
                              (heap-vacuum-scan-page relfilenode block oldest-xmin freeze-cutoff
                                                     accounting-xmin unindexed-fsm status count-live-p
                                                     survey-range-function vm-known-clear-p (= block next-pack-block))
                            (when (or heap-write-p offsets) (setf try-publish-visibility nil))
                            (when count-live-p
                              (incf scanned-pages)
                              (when new-page-p (incf scanned-new-pages))
                              (incf live-tuples live))
                            (incf retained-dead retained)
                            ;; Predict pruning only on the next consecutive page.
                            (when (or offsets (plusp reclaimed-now)) (setf next-pack-block (1+ block)))
                            (incf pending-count reclaimed-now)
                            (when offsets
                              (unless pending-store (setf pending-store (make-btree-vacuum-tid-blocks)))
                              (setf (gethash block (btree-vacuum-tid-blocks-table pending-store)) offsets)
                              (push block pending-blocks)
                              (incf pending-count dead-count))
                            (when (or changed offsets) (setf batch-dirty t))
                            (when new-status (setf status new-status))))
                      (let ((pages (if end (- end block) 1)))
                        (when (logtest +vm-all-visible-bit+ status) (incf all-visible-pages pages))
                        (when (logtest +vm-all-frozen-bit+ status) (incf all-frozen-pages pages))
                        (incf pages-in-batch pages)
                        (incf block (1- pages))))
                    (when after-page-function
                      (funcall after-page-function relfilenode block)))
                  (when (or (>= pending-count (if indexes +vacuum-max-indexed-dead-tids+ +vacuum-max-dead-tids+))
                            (>= pages-in-batch +vacuum-max-pages-per-batch+))
                    (finish-batch (1+ block))
                    (setf pending-blocks nil
                          pending-store nil
                          pending-count 0
                          pages-in-batch 0
                          batch-dirty nil)))
         (finish-batch nblocks)
         (values retained-dead reclaimed nblocks all-frozen-pages all-visible-pages
                 scanned-pages live-tuples scanned-new-pages))))))

(defun heap-vacuum-relation
    (relfilenode index-relfilenodes oldest-xmin freeze-cutoff
     &key after-page-function)
  "Acquire maintenance locks and lazy-vacuum one heap relation."
  (with-relation-maintenance-locks
      ((cons relfilenode index-relfilenodes))
    (heap-vacuum-relation-locked relfilenode index-relfilenodes
                                 oldest-xmin freeze-cutoff
                                 :after-page-function after-page-function)))
