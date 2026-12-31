;;;; Checked page runs, deferred heap writes and primary application.

(in-package #:pg)

(defun wal-primary-map-page-spool (spool visitor &optional defer-resident-p claim-pages)
  "Validate each staged record before VISITOR receives its page spans and bytes.
VISITOR must consume the record bytes before returning because storage can be reused.
During maintenance apply, SMGR can instead take ownership of an entire validated
resident event. Only these immutable events survive the end of the spool."
  (let ((scratch nil)
        (preflights (and (eq spool (car *wal-resident-page-preflights*))
                         (not (logical-spool-stream spool))
                         (cdr *wal-resident-page-preflights*))))
    (call-with-wal-spool-owner
     spool
     (lambda ()
       (logical-spool-map-events
        spool
        (lambda (event)
          (unless (>= (length event) +wal-primary-page-spool-prefix-size+)
            (error "invalid primary WAL page spool record"))
          (let ((version (wal-u32 event 0))
                (lsn (wal-u64 event 4))
                (proof (when preflights (gethash event preflights))))
            (cond ((/= version +wal-version+)
                   (setf scratch (wal-visit-claim-receipt event claim-pages visitor scratch)))
                  ((and visitor proof (wal-resident-page-preflight-validated-p proof))
                   (wal-check-resident-page-preflight event proof lsn)
                   (let ((spans (wal-resident-page-preflight-locations proof)))
                     (if (and defer-resident-p (smgr-defer-resident-record event spans))
                         (setf (wal-resident-page-preflight-retained-p proof) t)
                         (funcall visitor spans event))))
                  (t
                   (let ((locations (wal-read-page-image-record
                                     event lsn +wal-primary-page-spool-prefix-size+
                                     (if (or visitor proof) :locations :validate))))
                     (cond (visitor (funcall visitor locations event))
                           (proof
                            (setf (wal-resident-page-preflight-locations proof) locations
                                  (wal-resident-page-preflight-validated-p proof) t))))))))
        :reuse-buffer-p t))))
  (values))

(defun wal-primary-map-page-receipts (spool source visitor)
  "Validate or apply receipts against the exact local WAL retained by the FIFO."
  (declare (notinline logical-spool-count))
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (unless (and (eq (wal-primary-receipt-source-incarnation source) *wal-storage-incarnation*)
               (eql (wal-primary-receipt-source-timeline source) *wal-insert-timeline*)
               (eq (wal-primary-receipt-source-namespace source) *wal-segment-namespace*)
               (<= 1 (logical-spool-count spool) +wal-max-primary-page-receipts+))
    (wal-invalid-input "invalid source for primary WAL page receipts"))
  ;; Before the terminal, the last output segment can still have buffered bytes.
  (unless visitor (finish-output *wal-output-stream*))
  (let ((buffer nil) (stream nil) (open-segment nil) (previous-end 0)
                     (limit (if visitor *wal-durable-lsn* *wal-end-lsn*)))
    (unwind-protect
         (call-with-wal-spool-owner
          spool
          (lambda ()
            (logical-spool-map-events
             spool
             (lambda (receipt)
               (unless (= (length receipt) +wal-primary-page-receipt-size+)
                 (wal-invalid-input "invalid primary WAL page receipt size"))
               (let* ((start (wal-u64 receipt 0))
                      (end (wal-u64 receipt 8))
                      (segment (floor start +wal-segment-size+)))
                 (unless (<= previous-end start end limit)
                   (wal-invalid-input "out-of-order primary WAL page receipt at ~d" start))
                 (unless (eql segment open-segment)
                   (when stream (close stream))
                   (setf stream nil
                         stream (open (wal-segment-path segment)
                                      :direction :input :element-type '(unsigned-byte 8))
                         open-segment segment))
                 (setf buffer
                       (wal-read-primary-page-receipt stream start end (wal-u32 receipt 16) buffer)
                       previous-end end)
                 (let ((locations (wal-read-page-image-record
                                   buffer end +wal-header-size+
                                   (if visitor :locations :validate))))
                   (when visitor (funcall visitor locations buffer))))))))
      (when stream (close stream))))
  (values))

(defun wal-primary-seal-page-spool (spool &optional receipt-source)
  "Preflight every staged record before publishing a terminal WAL record."
  (call-with-wal-spool-owner spool (lambda () (logical-spool-seal spool)))
  (if receipt-source
      (wal-primary-map-page-receipts spool receipt-source nil)
      (wal-primary-map-page-spool spool nil nil *wal-page-cache*))
  (values))

(defvar *wal-batch-page-writes-p* nil)
(defconstant +wal-page-write-run-limit+ +port-relation-write-vector-limit+)

(defun wal-restore-primary-page-span (page event span)
  (destructuring-bind (node block fork offset &optional lower gap compressed-end) span
    (declare (ignore node block fork))
    (cond (compressed-end (wal-restore-lz4-page-image page event offset compressed-end))
          (gap (wal-restore-heap-image-gap page event offset (+ offset (- +blcksz+ gap)) lower gap))
          (t (replace page event :start2 offset :end2 (+ offset +blcksz+))))))

(defun wal-full-page-span-p (span)
  "True when the validated span needs neither gap filling nor decompression."
  (not (or (sixth span) (seventh span))))

(defun wal-primary-page-span-run-length (spans &optional full-images-only-p)
  "Count the bounded sequential prefix of one record's validated locations.
A gap or compressed image needs restoration before writing."
  (destructuring-bind (node block fork &rest fields) (first spans)
    (declare (ignore fields))
    (loop for span in spans
          for (next-node next-block next-fork) = span
          for index below +wal-page-write-run-limit+
          while (and (= node next-node) (eq fork next-fork) (= next-block (+ block index))
                     (or (not full-images-only-p) (wal-full-page-span-p span)))
          count t)))

(defun wal-medium-gap-run-p (spans count)
  "Use matching endpoint gaps to select full runs likely to reuse ranges.
Each slot's actual range still determines whether it can skip zeroing."
  (when (= count +wal-page-write-run-limit+)
    (let* ((first (first spans))
           (last (nth (1- count) spans))
           (gap (sixth first)))
      (and gap (wal-medium-encoded-gap-p gap)
           (eql gap (sixth last))
           (eql (fifth first) (fifth last))))))

(defun wal-maintenance-run-gap-ranges (scratch spans count)
  "Use zero-range facts only within the scan that owns the write slab."
  (when scratch
    (let ((ranges (cdr scratch)))
      (cond ((and *smgr-deferred-write-owner* (wal-medium-gap-run-p spans count))
             (or ranges
                 (setf (cdr scratch)
                       (make-array +wal-page-write-run-limit+ :element-type '(unsigned-byte 32)
                                                              :initial-element 0))))
            (ranges (fill ranges 0) nil)))))

(declaim (inline wal-fill-primary-page-span-run))

(defun wal-fill-primary-page-span-run (slab page event spans count gap-ranges)
  "Fill the private write slab and track its known zero ranges when supplied.
Zero means unknown. Other entries pack the lower and upper byte offsets."
  (declare (type (or null (simple-array (unsigned-byte 32) (*))) gap-ranges))
  (loop for span in spans
        for (nil nil nil offset lower gap compressed-end) = span
        for index below count
        for destination = (* index +blcksz+)
        for previous = (when gap-ranges (aref gap-ranges index))
        do (when gap-ranges
             ;; Invalidate before any operation that could partially change the slot.
             (setf (aref gap-ranges index) 0))
           (cond ((and gap-ranges gap (wal-medium-encoded-gap-p gap))
                  (let* ((upper (+ lower gap))
                         (range (logior lower (ash upper (integer-length +blcksz+)))))
                    (wal-restore-heap-image-gap-at slab destination event offset
                                                   (+ offset (- +blcksz+ gap)) lower gap
                                                   (= previous range))
                    (setf (aref gap-ranges index) range)))
                 ((or gap compressed-end)
                  (replace slab (wal-restore-primary-page-span page event span) :start1 destination))
                 (t
                  (replace slab event :start1 destination :start2 offset
                                      :end2 (+ offset +blcksz+))))))

(defun wal-write-primary-page-span-run (slab page event spans count &optional gap-ranges)
  ;; The literal NIL lets the ordinary fill specialize away range tracking.
  (if gap-ranges
      (wal-fill-primary-page-span-run slab page event spans count gap-ranges)
      (wal-fill-primary-page-span-run slab page event spans count nil))
  (destructuring-bind (node block fork &rest fields) (first spans)
    (declare (ignore fields))
    (smgr-write-page-run node block fork slab count)))

(defvar *wal-deferred-page-spool* nil
  "The exact durable maintenance spool allowed to defer home writes during heap vacuum.")

(defvar *wal-deferred-heap-owner* nil
  "The storage reservation scoped to the current heap vacuum.")

(defun call-with-wal-deferred-heap-pages (relfilenode function)
  "Keep any durable deferred pages owned until this heap scan completes or unwinds."
  (let ((*wal-deferred-heap-owner* nil))
    (unwind-protect
         (progn
           (sb-sys:without-interrupts
             (sb-thread:with-mutex (*wal-lock*)
               (when (and *wal-ready* (not *wal-poisoned*))
                 (setf *wal-deferred-heap-owner*
                       (smgr-begin-deferred-pages relfilenode *wal-storage-incarnation*)))))
           (funcall function))
      (when (and *wal-deferred-heap-owner* (not *wal-poisoned*))
        (sb-sys:with-deadline (:seconds nil :override t)
          (sb-sys:without-interrupts
            (with-wal-publication-fence (begin-publication)
              (begin-publication)
              (smgr-finish-deferred-pages *wal-deferred-heap-owner*))))))))

(defun wal-admit-persisted-page-span (pages event span successor-pages file version)
  "Transfer an unborrowed resident WAL vector after its complete home write.
The WAL lock excludes new borrows of the dirty reference during transfer.
SUCCESSOR-PAGES is the next queued map, used only to avoid caching a page
already superseded by the next publication."
  (destructuring-bind (node block fork offset &optional lower gap compressed-end) span
    (declare (ignore lower))
    (when (and (eq fork :main) (not (or gap compressed-end))
               ;; Normal clean misses also require a recognized page layout.
               (= (page-u16 event (+ offset +pd-pagesize-version-off+))
                  (logior +blcksz+ +pg-page-layout-version+)))
      (let ((key (wal-page-key node block fork)))
        (declare (dynamic-extent key))
        (let* ((reference (gethash key pages))
               (page (when (wal-dirty-reference-p reference)
                       (wal-dirty-reference-page reference))))
          ;; Keep a superseded page eligible for recycling after retirement.
          ;; Check only the immediate successor to bound work per page.
          (when (and page
                     (not (and successor-pages (gethash key successor-pages)))
                     (wal-dirty-reference-recyclable-p reference)
                     (not (buf-page-borrowed-p page))
                     (smgr-admit-written-clean-page (wal-dirty-reference-key reference) page
                                                    event offset *wal-storage-incarnation* file version))
            ;; The dirty reference still accounts for the bytes until FIFO retirement.
            (setf (wal-dirty-reference-recyclable-p reference) nil)))))))

(defvar *wal-maintenance-page-write-scratch* nil
  "Optional scan-owned (SLAB . ZERO-RANGES) pair, allocated lazily.")

(defvar *wal-maintenance-batched-page-spool* nil
  "Exact maintenance spool allowed to use the scan's page-write slab.")

(defun wal-maintenance-run-writable-p (spans count event)
  "Return true if this run cannot contain a page eligible for a deferred heap write."
  (let ((owner *smgr-deferred-write-owner*))
    (or (null owner)
        (not (and (= (caar spans) (smgr-deferred-page-owner-node owner))
                  (eq (third (first spans)) :main)))
        ;; Gap images retain the complete page header. Keep compressed images
        ;; and existing pages that might qualify on the scalar deferral path.
        (loop for span in spans repeat count
              always (or (>= (second span) (smgr-deferred-page-owner-blocks owner))
                         (and (null (seventh span))
                              (not (smgr-deferred-prefix-header-p event (fourth span)))))))))

(defun wal-primary-apply-page-spool (spool &key split-p fault-on-first-write receipt-source cache-pages transaction-p successor-pages transaction-pages)
  "Apply validated page spans, preserving the batch's split fault point.
Transaction runs write full images directly from the validated record.
Single pages retain the caller's choice of buffered or positional writes.
Default maintenance runs amortize slab filling over at least four pages.
The explicit batching flag retains its existing short-run and deferral policy."
  (when cache-pages (assert (sb-thread:holding-mutex-p *wal-lock*)))
  (let* ((buffers (and transaction-p (sb-thread:holding-mutex-p *wal-lock*)
                       (wal-transaction-buffers-under-lock)))
         (pool (when buffers (wal-transaction-buffers-pages buffers)))
         (page nil)
         (maintenance-scratch (when (eq spool *wal-maintenance-batched-page-spool*)
                                *wal-maintenance-page-write-scratch*))
         (slab (car maintenance-scratch))
         (*smgr-deferred-write-owner*
           (when (and *wal-deferred-page-spool* (eq spool *wal-deferred-page-spool*)
                      (not split-p) *wal-deferred-heap-owner*
                      (eq *wal-storage-incarnation*
                          (smgr-deferred-page-owner-incarnation *wal-deferred-heap-owner*)))
             *wal-deferred-heap-owner*))
         (batch-p (or transaction-p *wal-batch-page-writes-p* maintenance-scratch))
         ;; Keep scalar writes through the selected split page, even across records.
         (awaiting-split-p (and split-p fault-on-first-write)))
    (labels ((scratch-page ()
               ;; Restoration overwrites every byte. Keep this vector private
               ;; until all scalar writes and any split fault hooks return.
               (or page (setf page (or (wal-take-recycled-dirty-page pool) (make-page)))))
             (write-run (pending count event)
               (if (> count 1)
                   (let* ((*port-positional-relation-io-p*
                            (or transaction-p *port-positional-relation-io-p*))
                          (offsets
                            (when (and *port-positional-relation-io-p*
                                       (typep event '(simple-array (unsigned-byte 8) (*))))
                              (loop for span in pending
                                    repeat count
                                    unless (wal-full-page-span-p span) do (return nil)
                                      collect (fourth span)))))
                     (if offsets
                         (destructuring-bind (node block fork &rest fields) (first pending)
                           (declare (ignore fields))
                           (smgr-write-page-run node block fork event count offsets))
                         (progn
                           (unless slab
                             (setf slab (make-array (* +wal-page-write-run-limit+ +blcksz+)
                                                    :element-type '(unsigned-byte 8)))
                             (when maintenance-scratch
                               (setf (car maintenance-scratch) slab
                                     (cdr maintenance-scratch) nil)))
                           (wal-write-primary-page-span-run
                            slab (scratch-page) event pending count
                            (wal-maintenance-run-gap-ranges maintenance-scratch pending count)))))
                   (destructuring-bind (relfilenode block fork &rest fields) (first pending)
                     (declare (ignore fields))
                     (multiple-value-prog1
                         (smgr-write relfilenode block
                                     (wal-restore-primary-page-span (scratch-page) event (first pending)) fork)
                       (when (and awaiting-split-p
                                  (or (null *wal-test-pause-relfilenode*)
                                      (and (eql *wal-test-pause-relfilenode* relfilenode)
                                           (plusp block))))
                         (setf awaiting-split-p nil)
                         (wal-test-pause :after-btree-split-page-write))))))
             (apply-record (spans event)
               (loop with pending = spans
                     while pending
                     do (let ((count (if (and batch-p (not awaiting-split-p))
                                         (let ((run (wal-primary-page-span-run-length pending transaction-p)))
                                           (if (or transaction-p *wal-batch-page-writes-p*
                                                   (and (>= run 4)
                                                        (wal-maintenance-run-writable-p pending run event)))
                                               (max 1 run)
                                               1))
                                         1)))
                          (multiple-value-bind (ignored file version) (write-run pending count event)
                            (declare (ignore ignored))
                            (when (and cache-pages file)
                              (loop for span in pending repeat count
                                    do (wal-admit-persisted-page-span cache-pages event span
                                                                      successor-pages file version))))
                          (setf pending (nthcdr count pending))))))
      (if receipt-source
          (wal-primary-map-page-receipts spool receipt-source #'apply-record)
          (wal-primary-map-page-spool spool #'apply-record
                                      (and *smgr-deferred-write-owner* (null cache-pages)) transaction-pages)))
    (when (and page pool)
      (let ((*wal-dirty-page-recycle-pool* pool))
        (wal-recycle-retired-dirty-page page t))))
  (values))
