;;;; Primary WAL transaction and maintenance publication.

(in-package #:pg)

(declaim (ftype function wal-validate-logical-binary-capability-under-lock))

(defun wal-preflight-publication-pressure (keys resets)
  "Project the incoming publication and settle predecessors if it exceeds a limit.
Return the revised ticket and whether this publication must complete synchronously
before asynchronous acceptance."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (flet ((project ()
           (let ((ticket (wal-project-publication-pressure keys resets)))
             (values ticket (wal-incoming-pressure-exceeded-p ticket t)))))
    (multiple-value-bind (ticket exceeded-p) (project)
      (if (and exceeded-p *wal-pending-page-publication*)
          (progn (wal-settle-page-publications-under-lock) (project))
          (values ticket exceeded-p)))))

(defun wal-publication-pressure-requires-flush-p (owner projection forced-p)
  "Recheck the prepared owner's actual cost before publication.
Force synchronous completion if the actual ticket exceeds its projection,
a limit is exceeded, or preflight already required it."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (unless (and (eq :stack (wal-page-publication-state owner))
               (wal-page-publication-prepared-p owner))
    (wal-invalid-input "pressure recheck requires an unpublished prepared owner"))
  (let ((actual (wal-page-publication-pressure-ticket owner)))
    (unless (and (wal-pressure-ticket-p actual) (wal-pressure-ticket-p projection))
      (wal-invalid-input "missing WAL publication pressure ticket"))
    (or forced-p
        ;; Matching tickets still require the live cleanup-domain check.
        (and (not (equalp actual projection))
             (let ((projected (wal-pressure-ticket-footprint projection)))
               (loop for (key value) on (wal-pressure-ticket-footprint actual) by #'cddr
                       thereis (> value (getf projected key 0)))))
        (wal-incoming-pressure-exceeded-p actual))))

(defun wal-create-restore-point (name)
  "Flush a named bookmark and all earlier accepted WAL before returning its end."
  (with-wal-publication-fence (begin-publication)
    (wal-settle-page-publications-under-lock)
    (let ((payload (wal-encode-restore-point name (postgres-current-timestamp))))
      (begin-publication)
      (wal-append-batch-start)
      (prog1 (wal-append-record +wal-record-restore-point+ 0 payload)
        (wal-flush)))))

(defun wal-admit-transaction-under-lock (xid logical-changes &key catalog-payload synchronous-p)
  "Prepare and queue a transaction's pages and CLOG completion under WAL lock.
Reserve against the planned terminal end before attempting insertion. Publish
only after the actual end matches, then hand the owner to the FIFO. An
unattempted reservation can be cancelled; an ambiguous attempt retains its owner
for fail-stop handling. Return the owner and actual terminal end.
Caller masks interrupts through handoff and fences incomplete publication.
Pressure may settle predecessors before this batch starts. The third value
requires synchronous completion of this owner before any asynchronous acceptance.
SYNCHRONOUS-P commits the caller to flushing before acceptance.
This helper does not flush the new owner or provide an acceptance receipt."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (wal-check-page-publication-queue-under-lock)
  (clog-check-queued-commits-under-wal-lock)
  (wal-validate-logical-binary-capability-under-lock xid)
  (when (and (fboundp 'transaction-has-relation-replacements-p)
             (funcall 'transaction-has-relation-replacements-p
                      (when (boundp '*backend*) (symbol-value '*backend*))))
    (wal-settle-page-publications-under-lock)
    (wal-require-no-pending-storage))
  (let* ((resets
           (when (fboundp 'publish-transaction-replacements-under-wal-lock)
             (funcall 'publish-transaction-replacements-under-wal-lock
                      (when (boundp '*backend*) (symbol-value '*backend*)))))
         (keys (wal-primary-page-keys))
         (split-p *wal-pending-btree-split*)
         (claim-write nil) (inserts nil))
    (wal-primary-preflight-page-keys keys)
    (multiple-value-bind (projection forced-p)
        ;; Only retained owners need an admission budget. An existing FIFO
        ;; can require settlement before insertion even for a synchronous commit.
        (when (or (not synchronous-p) *wal-pending-page-publication*)
          (wal-preflight-publication-pressure keys resets))
      (with-wal-primary-page-spool (spool publication)
        (wal-append-running-xacts-under-lock xid)
        (let ((start (wal-append-batch-start)))
          (wal-primary-record-page-xids keys start)
          ;; Splits keep their full images and the ordinary apply order.
          ;; An insert can reuse a full record only in an ordinary batch.
          (unless (or resets catalog-payload)
            (setf claim-write (wal-begin-claim-write xid start keys))))
        (dolist (reset resets)
          (wal-append-record +wal-record-relation-reset+ xid
                             (wal-encode-relation-reset (first reset) (second reset))))
        (setf inserts (wal-append-transaction-pages keys spool claim-write split-p))
        (wal-primary-seal-page-spool spool)
        (wal-prepare-page-publication-under-lock publication xid resets split-p)
        (setf forced-p (or synchronous-p
                           (wal-publication-pressure-requires-flush-p publication projection forced-p)))
        (when logical-changes (wal-append-logical-changes xid logical-changes))
        (when catalog-payload
          (wal-append-catalog-chunks catalog-payload (wal-catalog-chunk-count catalog-payload)))
        (when *wal-output-stream* (finish-output *wal-output-stream*))
        (wal-test-pause :after-page-images)
        (let* ((timestamp (postgres-current-timestamp))
               (type (if catalog-payload +wal-record-catalog-transaction-commit+ +wal-record-commit+))
               (payload (if catalog-payload
                            (wal-encode-catalog-transaction-commit timestamp catalog-payload)
                            (wal-encode-commit-timestamp timestamp)))
               (size (+ +wal-header-size+ (length payload)))
               (planned-end (+ (wal-next-record-start size) size))
               (completion (clog-reserve-commit-under-wal-lock xid planned-end publication)))
          (assert (eq completion (wal-page-publication-completion publication)))
          (wal-test-pause :after-clog-reservation)
          (clog-begin-reserved-commit-under-wal-lock completion publication)
          (wal-test-pause :before-terminal-append)
          (let ((end (wal-append-record type xid payload)))
            (wal-note-outcome-under-lock timestamp)
            (clog-publish-reserved-commit-under-wal-lock completion publication end)
            (wal-test-pause :before-page-publication-transfer)
            (wal-publish-page-publication-under-lock publication end)
            (wal-publish-claim-anchors claim-write end)
            (when inserts (wal-publish-insert-bases claim-write inserts end))
            (wal-test-pause :after-page-publication-transfer)
            (values publication end forced-p)))))))

(defun wal-commit-transaction
    (xid after-durable-function &key logical-changes terminal-durable-function
                                  (source-id nil source-id-supplied-p) accepted-function
                                  (local-durability :flush) catalog-payload catalog-create-nodes
                                  catalog-database-oid catalog-logical-ddl)
  "Publish XID's commit and return its end and immutable historical receipt.
LOCAL-DURABILITY defaults to :FLUSH. :ASYNC can accept a queued owner
without flushing when pressure, resets and writer availability permit it. The
FIFO retains the owner's pages, spool and CLOG completion independent of the
backend. Otherwise flush and apply through this owner before acceptance; reset
descriptors remain owned through AFTER-DURABLE-FUNCTION.

A receipt records whether durability was observed at acceptance; it is not
upgraded later. The async path calls neither durable callback. On the flush path
TERMINAL-DURABLE-FUNCTION observes the exact end after flush and before
AFTER-DURABLE-FUNCTION. Without WAL, the latter must write the commit status and the
receipt has no WAL end or proof. Incomplete publication is fail-stopped by the
publication fence.

SOURCE-ID must be an explicit immutable symbol or integer when WAL is ready;
NIL is valid. ACCEPTED-FUNCTION receives the returned receipt under the interrupt
mask and must only latch scalar ownership and receipt state, without allocation,
I/O or locks. With WAL it runs under the publication fence and WAL mutex."
  (wal-require-local-commit-durability local-durability)
  (when (and catalog-payload (or (not *wal-ready*) (not (wal-normal-transaction-xid-p xid))))
    (error "catalog transaction publication requires native WAL and an XID"))
  (when catalog-create-nodes
    (unless catalog-payload (error "new catalog forks require a catalog terminal"))
    (dolist (node catalog-create-nodes)
      (unless (and (current-relation-replacement node :main)
                   (not (probe-file (relation-file-path node))))
        (error "catalog transaction applies an invalid provisional node ~d" node))))
  (when (and *wal-ready* (not source-id-supplied-p))
    (error "WAL commit requires an explicit source identity"))
  (unless (typep source-id '(or symbol integer))
    (error "WAL commit source identity must be immutable"))
  (unless *wal-ready*
    (sb-thread:with-mutex (*wal-lock*) (wal-require-no-pending-storage))
    (sb-sys:without-interrupts
      (when (fboundp 'publish-transaction-replacements-under-wal-lock)
        (with-wal-critical
          (funcall 'publish-transaction-replacements-under-wal-lock
                   (when (boundp '*backend*) (symbol-value '*backend*)) t)))
      (funcall after-durable-function nil)
      (let ((receipt (%make-wal-commit-receipt xid source-id nil nil)))
        (when accepted-function (funcall accepted-function receipt))
        (return-from wal-commit-transaction (values nil receipt)))))
  (let ((commit-lsn nil) (receipt nil) (logical-capture-p nil)
                         (apply-catalog (when catalog-payload (wal-prepare-catalog-record catalog-payload))))
    (sb-sys:without-interrupts
      (with-wal-publication-fence (begin-publication)
        (wal-check-page-publication-queue-under-lock)
        (clog-check-queued-commits-under-wal-lock)
        (wal-validate-logical-binary-capability-under-lock xid)
        (block publish-commit
          (when (and catalog-database-oid
                     (if catalog-logical-ddl
                         (eq :incompatible (wal-transactional-ddl-mode-under-lock catalog-database-oid))
                         (wal-logical-catalog-event-needed-under-lock-p catalog-database-oid)))
            (setf logical-capture-p t)
            (return-from publish-commit))
          (when (and (fboundp 'transaction-has-relation-replacements-p)
                     (funcall 'transaction-has-relation-replacements-p
                              (when (boundp '*backend*) (symbol-value '*backend*))))
            (wal-settle-page-publications-under-lock)
            (wal-require-no-pending-storage))
          (begin-publication)
          (multiple-value-bind (publication end forced-p)
              (wal-admit-transaction-under-lock xid logical-changes :catalog-payload catalog-payload
                                                                    :synchronous-p (eq local-durability :flush))
            (setf commit-lsn end)
            (if (and (eq :async local-durability)
                     (not forced-p)
                     (null apply-catalog)
                     (null (wal-page-publication-resets publication))
                     (primary-wal-writer-available-under-lock-p))
                (progn
                  (setf receipt (%make-wal-commit-receipt xid source-id commit-lsn nil))
                  (wal-slot-record-xid-commit-under-wal-lock xid commit-lsn)
                  (clog-accept-publication-under-wal-lock publication)
                  (wal-request-async-flush-under-lock commit-lsn))
                (progn
                  (wal-flush)
                  (when terminal-durable-function (funcall terminal-durable-function commit-lsn))
                  ;; Ordinary replacement assumes a committed main fork. Newly
                  ;; reserved nodes cannot exist on disk before this WAL boundary.
                  (when apply-catalog (wal-test-pause :after-catalog-transaction-wal-flush))
                  (dolist (node catalog-create-nodes) (smgr-create node))
                  (wal-drain-page-publication-prefix-under-lock publication :fault-on-first-write t)
                  (wal-slot-record-xid-commit-under-wal-lock xid commit-lsn)
                  (wal-test-pause :after-wal-flush)
                  (wal-complete-publication-status-under-lock publication)
                  (when apply-catalog
                    ;; A relation may have page images earlier in the transaction
                    ;; that drops it. Apply its pages before removing the fork.
                    (wal-drain-page-publications-through-under-lock publication :fault-on-first-write t)
                    (incf *wal-catalog-flush-generation*)
                    (funcall apply-catalog))
                  (funcall after-durable-function commit-lsn)
                  (unless apply-catalog
                    (wal-drain-page-publications-through-under-lock publication :fault-on-first-write t))
                  (setf receipt (%make-wal-commit-receipt xid source-id commit-lsn t)))))
          (when accepted-function (funcall accepted-function receipt)))))
    (when logical-capture-p
      (ereport "0A000" "transactional DDL requires compatible logical replication slots"))
    (values commit-lsn receipt)))

(defvar *wal-maintenance-page-receipt-observer* nil
  "Optional owner for full-image addresses from completed maintenance batches.")

(defvar *wal-maintenance-redo-candidate-function* nil
  "Optional scan-local lookup of a compact edit for the current dirty reference.")

(defun wal-plan-compact-maintenance-pages (keys)
  "Partition pages into qualified edits and ordinary full images."
  (let ((full nil) (compact nil))
    (dolist (key keys)
      (destructuring-bind (node fork block) key
        (let* ((xids (gethash key *wal-page-cache-xids*))
               (edit (and (eq fork :main) (member 0 xids)
                          (every (lambda (xid) (< xid 3)) xids)
                          (funcall *wal-maintenance-redo-candidate-function* node block
                                   (gethash key *wal-page-cache*)))))
          (if edit
              (push edit compact)
              (push key full)))))
    (values (nreverse full) (nreverse compact))))

(defconstant +wal-vacuum-pages-per-record+ 128
  "Keep private apply records near 1 MiB. A few complete records and a
variable tail fit in the maintenance recycle pool even when the fraction of
pages eligible for compact redo changes between publications.")

(defun wal-append-compact-maintenance-pages (entries spool reuse-pool)
  "Append compact records and stage their directly encoded primary apply images.
The resident spool owns its images. A successful disk append releases its source buffer."
  (let ((prefix +wal-primary-page-spool-prefix-size+) (receipts nil))
    (loop with spill-buffer = nil
          with gap-scratch = nil
          while entries
          for chunk = (loop repeat +wal-vacuum-pages-per-record+
                            while entries collect (pop entries))
          for keys = (mapcar #'wal-vacuum-edit-key chunk)
          for savings = (if *wal-certified-page-gaps-p* (wal-page-gap-savings keys) 0)
          for image-bytes = (- (loop for key in keys sum (wal-primary-page-key-image-size key)) savings)
          for encoded-size = (wal-vacuum-page-record-size chunk)
          for start = (wal-next-record-start (+ +wal-header-size+ encoded-size))
          for lsn = (+ start +wal-header-size+ encoded-size)
          for buffer = (if (logical-spool-stream spool)
                           spill-buffer
                           (when reuse-pool
                             (wal-take-recycled-page-event reuse-pool (+ prefix 4 image-bytes))))
          for event = (wal-encode-primary-page-images
                       keys image-bytes lsn prefix buffer
                       (when (plusp savings) (or gap-scratch (setf gap-scratch (make-page))))
                       chunk)
          do (unless (= lsn (wal-append-record +wal-record-vacuum-pages+ 0
                                               (wal-encode-vacuum-page-record chunk)))
               (error "compact vacuum WAL address changed while appending"))
             (when (some #'wal-vacuum-edit-retain-for-reap-p chunk) (push (cons lsn chunk) receipts))
             (wal-set-u32 event 0 +wal-version+)
             (wal-set-u64 event 4 lsn)
             (logical-spool-append spool event)
             (wal-note-resident-page-preflight spool event nil lsn nil)
             (when (logical-spool-stream spool) (setf spill-buffer event)))
    receipts))

(defun wal-commit-maintenance (&key dirty-page-watermark)
  "Durably publish staged storage maintenance without committing a user XID.
When DIRTY-PAGE-WATERMARK is supplied, recheck the active page count under the
WAL lock before publishing. Return true only if a batch was published."
  (declare (notinline logical-spool-events))
  (unless *wal-ready*
    (return-from wal-commit-maintenance (values)))
  (when *wal-lz4-maintenance-mode* (wal-ensure-lz4-compressor))
  (with-wal-publication-fence (begin-publication)
    (when (and dirty-page-watermark
               (< (hash-table-count *wal-page-cache*) dirty-page-watermark))
      (return-from wal-commit-maintenance nil))
    (wal-check-page-publication-queue-under-lock)
    (clog-check-queued-commits-under-wal-lock)
    (let ((keys (wal-primary-page-keys))
          (split-p *wal-pending-btree-split*)
          (receipts nil)
          (compact-receipts nil)
          (reuse-pool nil)
          (*wal-resident-page-preflights* nil))
      (wal-primary-preflight-page-keys keys)
      (with-wal-primary-page-spool (spool publication)
        (multiple-value-bind (full compact)
            (if (and *wal-maintenance-redo-candidate-function* (not split-p))
                (wal-plan-compact-maintenance-pages keys)
                (values keys nil))
          (let* ((source (unless compact (wal-maintenance-receipt-source full)))
                 (compress-p (case *wal-lz4-maintenance-mode*
                               (:all t)
                               (:spill (not (null source))))))
            (setf (wal-page-publication-receipt-source publication) source)
            (when (and (or full compact) (not (or split-p source compress-p)))
              (setf *wal-resident-page-preflights*
                    (cons spool (make-hash-table :test #'eq))))
            (begin-publication)
            (let* ((batch-start (wal-append-batch-start))
                   (observer (when (and *wal-maintenance-page-receipt-observer* (null compact))
                               (lambda (chunk start end fingerprints)
                                 (push (list batch-start start end chunk fingerprints) receipts)))))
              (wal-primary-record-page-xids keys batch-start)
              (setf reuse-pool (unless (or source compress-p) *wal-maintenance-page-event-pool*))
              (wal-primary-append-pages full spool :receipt-source source :compress-p compress-p
                                                   :receipt-observer observer :reuse-pool reuse-pool
                                                   :allow-certified-gaps-p (not split-p))
              (when compact
                (setf compact-receipts (wal-append-compact-maintenance-pages compact spool reuse-pool))))
            (wal-test-pause :after-maintenance-page-images :sync-output t)
            (if source
                (wal-primary-seal-page-spool spool source)
                (wal-primary-seal-page-spool spool))))
        (wal-prepare-page-publication-under-lock publication 0 nil split-p :kind :maintenance)
        (let ((end (wal-append-record +wal-record-maintenance+ 0
                                      (make-array 0 :element-type '(unsigned-byte 8)))))
          (wal-publish-page-publication-under-lock publication end))
        (wal-test-pause :after-page-publication-transfer)
        (wal-flush)
        (wal-test-pause :after-wal-flush)
        (let ((events (when reuse-pool (logical-spool-events spool)))
              (*wal-deferred-page-spool* (when *wal-deferred-heap-owner* spool))
              (*wal-maintenance-batched-page-spool* (when *wal-maintenance-page-write-scratch* spool)))
          (wal-drain-page-publications-through-under-lock publication :fault-on-first-write t)
          (when events (wal-recycle-page-events reuse-pool events :preflights (cdr *wal-resident-page-preflights*))))
        (loop for (lsn . chunk) in compact-receipts
              do (loop for edit in chunk
                       when (wal-vacuum-edit-retain-for-reap-p edit)
                         do (setf (wal-vacuum-edit-end edit) lsn)))
        (when receipts
          (dolist (receipt (nreverse receipts))
            (apply *wal-maintenance-page-receipt-observer* receipt))))))
  t)
