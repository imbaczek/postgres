;;;; Native WAL batch validation, staging, and redo.
(in-package #:pg)

(defvar *wal-recovery-page-spool-enabled* nil)

(defvar *wal-recovery-vacuum-pages-seen-p* nil)

(defvar *wal-recovery-row-edit-xid* nil
  "FullXID required at the terminal of a batch containing compact row edits.")

(defvar *wal-recovery-page-spool* nil
  "Recovery page spool, with an ordinary cleanup owner rather than WAL's domain.")

(defvar *wal-recovery-catalog-spool* nil
  "Owns catalog chunks until the batch terminal or recovery cleanup.")

(defun wal-recovery-close-spool (spool kind)
  (when spool
    (if (logical-spool-closed-p spool)
        (retry-query-temp-owner-cleanup (logical-spool-owner spool))
        (close-logical-spool spool))
    (unless (eq :resolved (query-temp-cleanup-owner-state (logical-spool-owner spool)))
      (error "recovery ~a spool cleanup failed" kind)))
  nil)

(defun wal-reassemble-catalog-chunks (expected-count expected-length)
  (let ((spool *wal-recovery-catalog-spool*))
    (multiple-value-bind (bytes count) (when spool (logical-spool-resource-size spool))
      (unless (and count
                   (eql expected-count *wal-recovery-catalog-chunk-count*)
                   (= expected-count *wal-recovery-catalog-next-chunk* count))
        (error "WAL catalog chunk sequence is incomplete"))
      (unless (= expected-length bytes)
        (error "WAL catalog chunks do not match their declared length")))
    (logical-spool-seal spool)
    (let ((payload (make-array expected-length :element-type '(unsigned-byte 8)))
          (offset 0))
      (logical-spool-map-events
       spool (lambda (chunk)
               (replace payload chunk :start1 offset)
               (incf offset (length chunk))))
      (unless (= offset expected-length)
        (error "WAL catalog spool length changed during reassembly"))
      (setf *wal-recovery-catalog-spool* (wal-recovery-close-spool spool "catalog"))
      payload)))

(defun wal-apply-catalog-image (deletes catalog-bytes)
  (wal-atomic-write-bytes (merge-pathnames "global/pg_catalog.dat" *pgdata*)
                          catalog-bytes :mode #o600)
  (dolist (relfilenode deletes)
    (smgr-forget relfilenode :delete t))
  (when deletes (fsync-directory (merge-pathnames "base/" *pgdata*))))

(defun wal-prepare-catalog-record (payload)
  "Validate a catalog payload and return the operation that publishes it."
  (multiple-value-bind (deletes catalog-bytes)
      (wal-decode-catalog-payload payload :borrow-image-p t)
    (lambda () (wal-apply-catalog-image deletes catalog-bytes))))

(defun wal-recovery-close-page-spool ()
  (setf *wal-recovery-page-spool*
        (wal-recovery-close-spool *wal-recovery-page-spool* "page"))
  (values))

(defmacro wal-append-recovery-spool (spool bytes)
  "Publish the recovery spool in SPOOL before the first append can acquire a file."
  `(progn
     (unless ,spool
       (sb-sys:without-interrupts
         (let ((*query-temp-file-limit-bytes* nil))
           (setf ,spool (make-logical-spool)))))
     (logical-spool-append ,spool ,bytes)))

(defun wal-recovery-stage-page-record (record)
  "Validate one page record before retaining its bounded raw payload."
  (let* ((payload (wal-record-payload record))
         (size (length payload))
         (event (make-array (+ 12 size) :element-type '(unsigned-byte 8))))
    (wal-decode-page-images payload (wal-record-end record) 0 t)
    (wal-set-u32 event 0 (wal-record-version record))
    (wal-set-u64 event 4 (wal-record-end record))
    (replace event payload :start1 12)
    (wal-append-recovery-spool *wal-recovery-page-spool* event))
  (values))

(defun wal-recovery-map-page-spool (&optional function)
  "Visit decoded records in WAL order, or validate the spool when FUNCTION is NIL."
  (when *wal-recovery-page-spool*
    (let ((scratch nil))
      (logical-spool-map-events
       *wal-recovery-page-spool*
       (lambda (event)
         (unless (>= (length event) 12) (error "invalid recovery page spool record"))
         (let ((version (wal-u32 event 0))
               (lsn (wal-u64 event 4)))
           (unless (= version +wal-version+)
             (error "invalid recovery page spool version"))
           (multiple-value-bind (images buffer)
               (wal-decode-page-images event lsn 12 (null function) scratch)
             (setf scratch buffer)
             (when function (funcall function images)))))
       :reuse-buffer-p t)))
  (values))

(defun wal-recovery-close-catalog-spool ()
  (setf *wal-recovery-catalog-spool*
        (wal-recovery-close-spool *wal-recovery-catalog-spool* "catalog"))
  (values))

(defun wal-recovery-discard-batch-spools ()
  "Close staged page and catalog resources before their batch state is replaced."
  (wal-recovery-close-page-spool)
  (wal-recovery-close-catalog-spool)
  (values))

(defun wal-recovery-reset-batch (active)
  "Discard staged batch records. ACTIVE starts a batch after a validated marker."
  (wal-recovery-discard-batch-spools)
  (unless active (setf *wal-recovery-reservation-batch-clean-p* nil))
  (setf *wal-recovery-group-active* active
        *wal-recovery-page-images* nil
        *wal-recovery-relation-resets* nil
        *wal-recovery-page-records-seen-p* nil
        *wal-recovery-vacuum-pages-seen-p* nil
        *wal-recovery-row-edit-xid* nil
        *wal-recovery-catalog-chunk-count* nil
        *wal-recovery-catalog-next-chunk* 0
        *wal-recovery-logical-catalog-event-p* nil)
  (wal-recovery-reset-logical-change-batch)
  (values))

(defun wal-recovery-note-page-record ()
  (wal-check-batch-page-record *wal-recovery-group-active* *wal-recovery-catalog-chunk-count*)
  (setf *wal-recovery-page-records-seen-p* t))

(defun wal-recovery-stage-logical-changes (record)
  (wal-check-batch-logical-changes *wal-recovery-logical-catalog-event-p* *wal-recovery-catalog-chunk-count*)
  (wal-recovery-accept-logical-change-chunk record))

(defun wal-recovery-append-catalog-chunk (bytes)
  "Retain validated catalog bytes in the batch's bounded scratch spool."
  (wal-append-recovery-spool *wal-recovery-catalog-spool* bytes))

(defun wal-recovery-stage-catalog-chunk (record)
  (multiple-value-bind (count bytes)
      (wal-decode-next-catalog-chunk record *wal-recovery-group-active*
                                     *wal-recovery-logical-catalog-event-p*
                                     *wal-recovery-catalog-chunk-count*
                                     *wal-recovery-catalog-next-chunk*)
    (wal-recovery-append-catalog-chunk bytes)
    (setf *wal-recovery-catalog-chunk-count* count)
    (incf *wal-recovery-catalog-next-chunk*)))

(defun wal-recovery-note-logical-catalog-event (record)
  (wal-check-batch-logical-catalog-event record *wal-recovery-group-active*
                                         *wal-recovery-logical-catalog-event-p*
                                         *wal-recovery-logical-chunk-count*)
  (setf *wal-recovery-logical-catalog-event-p* t))

(defun wal-replay-finish-batch (terminal-preparer &optional catalog-chunks-p)
  (unless *wal-recovery-group-active*
    (error "WAL terminal record appears outside a batch"))
  (when *wal-recovery-logical-chunk-count*
    (error "logical WAL chunks appear before a non-commit terminal"))
  (when (and *wal-recovery-catalog-chunk-count*
             (not catalog-chunks-p))
    (error "WAL catalog chunks lack a catalog commit record"))
  ;; Validate the terminal and every spooled page before destructive resets.
  ;; Chunked catalog metadata must be reassembled and decoded first. Apply
  ;; resets before the batch's page images; an incomplete batch applies neither.
  (let ((terminal-function (funcall terminal-preparer))
        (*smgr-redo-p* t))
    (unless (functionp terminal-function)
      (error "WAL terminal validation did not produce an apply operation"))
    (when *wal-recovery-page-spool*
      (logical-spool-seal *wal-recovery-page-spool*)
      (wal-recovery-map-page-spool))
    (wal-apply-relation-resets (mapcar #'cdr (reverse *wal-recovery-relation-resets*)))
    (if *wal-recovery-page-spool-enabled*
        (wal-recovery-map-page-spool #'wal-apply-page-images)
        (wal-apply-page-images (nreverse *wal-recovery-page-images*)))
    (funcall terminal-function))
  (wal-recovery-reset-batch nil))

(defun wal-recovery-decode-terminal (record)
  "Validate a complete native batch terminal and finish its staged resources."
  (when (and *wal-recovery-vacuum-pages-seen-p*
             (/= (wal-record-type record) +wal-record-maintenance+))
    (error "compact vacuum WAL requires a maintenance terminal"))
  (when (and *wal-recovery-row-edit-xid*
             (or (/= (wal-record-type record) +wal-record-commit+)
                 (not (eql (wal-record-xid record) *wal-recovery-row-edit-xid*))
                 *wal-recovery-relation-resets*))
    (error "WAL row edits require their writer's ordinary commit"))
  (multiple-value-bind (decoded length)
      (wal-decode-batch-terminal record *wal-recovery-group-active*
                                 *wal-recovery-reservation-batch-clean-p*
                                 *wal-recovery-catalog-chunk-count*
                                 *wal-recovery-relation-resets*
                                 *wal-recovery-logical-catalog-event-p*
                                 *wal-recovery-logical-chunk-count*)
    (let ((type (wal-record-type record)))
      (when (wal-transaction-terminal-type-p type)
        (wal-recovery-finish-logical-change-batch
         (wal-record-xid record) (= type +wal-record-catalog-transaction-commit+)))
      (if (or (= type +wal-record-catalog-commit+)
              (= type +wal-record-catalog-transaction-commit+))
          (wal-reassemble-catalog-chunks decoded length)
          decoded))))

(defvar *wal-recovery-required-clog-reset* nil
  "End of the first replacement required when startup found a short CLOG file.")

(defun wal-replay-transaction-status (record status)
  ;; Leave short CLOG files short until their proven replacement.
  (unless (and *wal-recovery-required-clog-reset*
               (< (wal-record-end record) *wal-recovery-required-clog-reset*))
    (clog-set (wal-record-xid record) status)))

(defun wal-replay-terminal (record)
  (let* ((type (wal-record-type record))
         (decoded (wal-recovery-decode-terminal record)))
    (wal-replay-finish-batch
     (lambda ()
       (cond
         ((= type +wal-record-commit+)
          (lambda () (wal-replay-transaction-status record +clog-committed+)))
         ((= type +wal-record-abort+)
          (lambda () (wal-replay-transaction-status record +clog-aborted+)))
         ((wal-catalog-terminal-type-p type)
          (let ((apply-catalog (wal-prepare-catalog-record decoded)))
            (lambda ()
              (funcall apply-catalog)
              (when (plusp (wal-record-xid record))
                (wal-replay-transaction-status record +clog-committed+)))))
         ((= type +wal-record-clog-reset+)
          (lambda () (clog-reset :wal-reset-p nil)))
         ((= type +wal-record-xid-reservation+)
          (lambda ()
            (unless (recovery-in-progress-p) (xid-restore-reservation-floor decoded))))
         (t #'values)))
     (or (= type +wal-record-catalog-commit+)
         (= type +wal-record-catalog-transaction-commit+)))))

(defvar *wal-recovery-page-anchor-reader* nil
  "Scoped predecessor reader for authorized compact-record recovery.")

(defun wal-recovery-stage-batch-record (record page-handler)
  "Stage a nonterminal batch record, returning NIL for terminal or unknown types.
Redo and history supply their own page handling after the common ordering checks."
  (wal-note-recovery-batch-record record)
  (let ((type (wal-record-type record)))
    (cond
      ((= type +wal-record-batch-start+)
       ;; Discard staged images from a crash tail before opening the next batch.
       (wal-recovery-reset-batch t))
      ((= type +wal-record-relation-reset+)
       (wal-recovery-stage-relation-reset record))
      ((= type +wal-record-pages+)
       (wal-recovery-note-page-record)
       (funcall page-handler record))
      ((wal-compact-page-record-p record)
       (error "compact WAL requires an authorized redo reader"))
      ((= type +wal-record-logical-changes+)
       (wal-recovery-stage-logical-changes record))
      ((= type +wal-record-logical-catalog-event+)
       (wal-recovery-note-logical-catalog-event record))
      ((= type +wal-record-catalog-chunk+)
       (wal-recovery-stage-catalog-chunk record))
      (t (return-from wal-recovery-stage-batch-record nil))))
  t)

(defun wal-recovery-stage-redo-pages (record)
  (if *wal-recovery-page-spool-enabled*
      (wal-recovery-stage-page-record record)
      (setf *wal-recovery-page-images*
            (nconc (reverse (wal-decode-page-images (wal-record-payload record)
                                                    (wal-record-end record)))
                   *wal-recovery-page-images*))))

(defun wal-replay-record (record)
  (when (> (wal-record-end record) *wal-checkpoint-lsn*)
    (if (wal-compact-page-record-p record)
        (progn
          (wal-note-recovery-batch-record record)
          (wal-recovery-stage-compact-page-record record *wal-recovery-page-anchor-reader*))
        (when (and (not (wal-recovery-stage-batch-record record #'wal-recovery-stage-redo-pages))
                   (wal-terminal-record-type-p (wal-record-type record)))
          (wal-replay-terminal record)))))

(defun wal-recovery-close-staging ()
  "On scan exit, attempt every cleanup even if an earlier resource fails to close."
  (unwind-protect (wal-recovery-close-page-spool)
    (unwind-protect (wal-recovery-close-catalog-spool)
      (wal-recovery-reset-logical-change-batch))))

(defmacro with-wal-replay-staging (() &body body)
  "Isolate one native batch decoder; primary redo and history share this state."
  `(let ((*wal-recovery-reservation-batch-clean-p* nil)
         (*wal-recovery-group-active* nil)
         (*wal-recovery-page-images* '())
         (*wal-recovery-relation-resets* nil)
         (*wal-recovery-page-records-seen-p* nil)
         (*wal-recovery-vacuum-pages-seen-p* nil)
         (*wal-recovery-row-edit-xid* nil)
         (*wal-recovery-page-spool* nil)
         (*wal-recovery-catalog-spool* nil)
         (*wal-recovery-catalog-chunk-count* nil)
         (*wal-recovery-catalog-next-chunk* 0)
         (*wal-recovery-logical-xid* nil)
         (*wal-recovery-logical-chunk-count* nil)
         (*wal-recovery-logical-next-chunk* 0)
         (*wal-recovery-logical-bytes* 0)
         (*wal-recovery-logical-catalog-event-p* nil))
     (unwind-protect
          (progn ,@body)
       (wal-recovery-close-staging))))

(defun wal-find-completed-page-record (scan batch-start record-start record-end decode
                                       &optional note-page-record)
  "Return DECODE's candidate and its terminal end only when its WAL batch completes.
NOTE-PAGE-RECORD observes page record boundaries before validation finishes.
SCAN calls its visitor from BATCH-START, honors :STOP, and enforces the owner's WAL scope."
  (let ((candidate nil)
        (anchor nil)
        (terminal-end nil)
        (deletes nil)
        (scratch nil))
    (with-wal-replay-staging ()
      (funcall
       scan
       (lambda (record)
         (let ((type (wal-record-type record)))
           (cond ((not *wal-recovery-group-active*)
                  (unless (and (= (wal-record-start record) batch-start)
                               (= type +wal-record-batch-start+))
                    (error "invalid WAL predecessor batch start")))
                 ((= type +wal-record-batch-start+)
                  (return-from wal-find-completed-page-record nil)))
           ;; Only a full image can supply bytes. Check sibling row edits and
           ;; their committing FullXID without following their own predecessors.
           (cond
             ((wal-row-edit-record-p record)
              (wal-note-recovery-batch-record record)
              (wal-recovery-note-page-record)
              (wal-recovery-check-row-edits record nil)
              nil)
             ((wal-recovery-stage-batch-record
               record
               (lambda (page-record)
                 (when note-page-record (funcall note-page-record page-record))
                 (let ((payload (wal-record-payload page-record))
                       (end (wal-record-end page-record)))
                   (if (and (= (wal-record-start page-record) record-start) (= end record-end))
                       (multiple-value-bind (images next-scratch)
                           (funcall decode payload end scratch)
                         (setf candidate images scratch next-scratch))
                       (setf scratch (nth-value 1 (wal-decode-page-images payload end 0 t scratch)))))))
              nil)
             ((wal-terminal-record-type-p type)
              (let ((decoded (wal-recovery-decode-terminal record)))
                (when (wal-catalog-terminal-type-p type)
                  (setf deletes (wal-decode-catalog-payload decoded :borrow-image-p t))))
              (wal-recovery-reset-batch nil)
              (when candidate
                (setf anchor candidate terminal-end (wal-record-end record)))
              :stop))))
       batch-start))
    (values anchor terminal-end deletes)))

(defun wal-index-anchor-page-locations (locations)
  "Index qualified spans and reject duplicate page identities in the record."
  (let ((index (make-hash-table :test #'equal)))
    (dolist (entry locations index)
      (destructuring-bind (node block fork &rest offsets) (first entry)
        (declare (ignore offsets))
        (let ((key (list node fork block)))
          (when (gethash key index)
            (error "ambiguous WAL page anchor"))
          (setf (gethash key index) entry))))))

(defun wal-index-anchor-record (bytes end offset &optional scratch borrowed-p)
  "Keep validated page locations with the wire bytes that contain them."
  (multiple-value-bind (locations next-scratch)
      (wal-read-page-image-record bytes end offset :anchor-locations scratch)
    (values (cons (if borrowed-p (copy-seq bytes) bytes)
                  (wal-index-anchor-page-locations locations))
            next-scratch)))

(defconstant +wal-anchor-directory-limit+ 8192
  "Maximum page record addresses retained across completed batches per reader.")

(defun wal-exclude-dropped-anchors (record deletes)
  "A catalog change can retire relations at the same terminal. Remove
those keys from the index, including on an exact reread. The temporary
map has at most one entry per page, independent of the catalog size."
  (when (and record deletes)
    (let ((keys (make-hash-table :test #'eql))
          (index (cdr record)))
      (maphash (lambda (key span)
                 (declare (ignore span))
                 (push key (gethash (first key) keys)))
               index)
      (dolist (node deletes)
        (dolist (key (gethash node keys)) (remhash key index))
        (remhash node keys))))
  record)

(defun wal-make-completed-page-anchor-reader (scan &key read-exact-record replay-limit)
  "Read exact pages from completed batches in an owner-authorized WAL scope.
READ-EXACT-RECORD takes a validated start, end, CRC and optional recycled
storage. It returns an owned wire record after verifying its contents.
REPLAY-LIMIT supplies the current bound. Discard the reader when the WAL scope
changes. Keep only the last indexed record's bytes. Reuse earlier batches'
verified addresses and catalog deletion IDs within a shared entry budget."
  (let ((cached-start nil)
        (cached-end nil)
        (cached-batch nil)
        (record nil)
        (batches (when read-exact-record (make-hash-table :test #'eql)))
        (address-count 0)
        (terminal-end nil))
    (labels ((scan-target (batch-start start end)
               (let ((pending (when read-exact-record (make-hash-table :test #'eql))))
                 (multiple-value-bind (candidate terminal deletes)
                     (wal-find-completed-page-record
                      scan batch-start start end
                      (lambda (payload end scratch)
                        (wal-index-anchor-record payload end 0 scratch t))
                      (when pending
                        (lambda (record)
                          (when pending
                            (if (or (null (wal-record-crc record))
                                    (>= (hash-table-count pending) +wal-anchor-record-address-limit+))
                                (setf pending nil)
                                (setf (gethash (wal-record-start record) pending)
                                      (cons (wal-record-end record) (wal-record-crc record))))))))
                   (when (and terminal replay-limit (> terminal (funcall replay-limit)))
                     (return-from scan-target nil))
                   (when (and candidate pending)
                     (let ((count (+ (hash-table-count pending) (length deletes))))
                       (when (<= count +wal-anchor-directory-limit+)
                         (when (> (+ address-count count) +wal-anchor-directory-limit+)
                           (clrhash batches)
                           (setf address-count 0))
                         (incf address-count count)
                         (setf (gethash batch-start batches) (list terminal pending deletes)))))
                   (setf terminal-end terminal)
                   (wal-exclude-dropped-anchors candidate deletes))))
             (read-target (addresses start end)
               (let ((address (gethash start addresses)))
                 (when (and address (= (car address) end))
                   ;; Invalidate before reusing storage. Even a failed CRC check
                   ;; may have overwritten bytes indexed by the previous lookup.
                   (let ((buffer (car record)))
                     (setf record nil cached-batch nil)
                     (wal-index-anchor-record (funcall read-exact-record start end (cdr address) buffer)
                                              end +wal-header-size+))))))
      (lambda (batch-start start end node fork block)
        (block lookup
          (let ((same-batch-p (eql batch-start cached-batch)))
            (when (and same-batch-p replay-limit terminal-end (> terminal-end (funcall replay-limit)))
              (return-from lookup nil))
            (unless (and same-batch-p (eql start cached-start) (eql end cached-end))
              (let* ((batch (and batches (gethash batch-start batches)))
                     (next (if batch
                               (and (or (null replay-limit) (<= (car batch) (funcall replay-limit)))
                                    (wal-exclude-dropped-anchors
                                     (read-target (second batch) start end) (third batch)))
                               (scan-target batch-start start end))))
                (when batch
                  (unless next (return-from lookup nil))
                  (setf terminal-end (car batch)))
                (setf record next
                      cached-batch (and record batch-start)
                      cached-start (and record start)
                      cached-end (and record end)))))
          (when record
            (let ((matched (gethash (list node fork block) (cdr record))))
              (when matched
                (destructuring-bind (span xids-start xids-end flags) matched
                  (let ((payload (car record)))
                    (make-wal-page-image
                     :relfilenode node :block block :fork fork
                     :page (wal-restore-primary-page-span (make-page) payload span)
                     :xids (loop for index from xids-start below xids-end by 8
                                 collect (wal-u64 payload index))
                     :provenance (ecase flags (0 :unknown) (2 :row) (3 :maintenance)))))))))))))

(defun wal-vacuum-redo-header (payload start end lsn)
  "Check a single page's original full image address and action framing."
  (unless (and (<= 0 start end (length payload))
               (<= +wal-vacuum-redo-header-size+ (- end start) +blcksz+))
    (error "invalid vacuum WAL redo bounds"))
  (let ((anchor-start (wal-u64 payload start))
        (anchor-end (wal-u64 payload (+ start 8)))
        (flags (wal-u16 payload (+ start 24)))
        (batch-start (wal-u64 payload (+ start 26))))
    (unless (and (< batch-start anchor-start anchor-end lsn) (member flags '(0 1 #.+wal-vacuum-leaf-delete+))
                 (or (= flags 1) (> (- end start) +wal-vacuum-redo-header-size+)))
      (error "invalid vacuum WAL redo header"))
    (values batch-start anchor-start anchor-end
            (ecase flags (0 nil) (1 t) (#.+wal-vacuum-leaf-delete+ :leaf)))))

(defun wal-reconstruct-vacuum-page (anchor-reader node block lsn payload destination &optional (start 0) (end (length payload)) (anchor-limit lsn))
  "Restore a main-fork redo payload via a reader scoped to authorized WAL."
  (multiple-value-bind (batch-start anchor-start anchor-end mode)
      (wal-vacuum-redo-header payload start end anchor-limit)
    (let* ((anchor (funcall anchor-reader batch-start anchor-start anchor-end node :main block))
           (source (when anchor (wal-page-image-page anchor))))
      (unless (and source (= (wal-u32 payload (+ start 16)) (wal-crc32 source)))
        (error "vacuum WAL redo predecessor mismatch"))
      (let ((actions (+ start +wal-vacuum-redo-header-size+)))
        (if (eq mode :leaf)
            (btree-vacuum-replay-leaf source destination payload actions end)
            (wal-apply-vacuum-page-actions source destination payload actions end mode)))
      (wal-stamp-page destination lsn node block)
      (unless (= (wal-u32 payload (+ start +wal-vacuum-result-crc-offset+)) (wal-crc32 destination))
        (error "vacuum WAL redo result mismatch"))
      destination)))

(defun wal-decode-vacuum-page-record (record anchor-reader &key locations-p)
  "Return reconstructed maintenance images, or only identities for WAL scans.
A location scan validates every header and action without accessing storage."
  (let* ((payload (wal-record-payload record))
         (limit (wal-record-start record))
         (count (if (< (length payload) 4)
                    (error "truncated vacuum WAL page count")
                    (wal-u32 payload 0)))
         (offset 4)
         (seen (make-hash-table :test #'equal))
         (images nil))
    (unless (<= 1 count +wal-max-page-images-per-record+)
      (error "invalid vacuum WAL page count"))
    (dotimes (index count)
      (unless (<= (+ offset 12) (length payload))
        (error "truncated vacuum WAL page identity"))
      (let* ((node (wal-u32 payload offset))
             (block (wal-u32 payload (+ offset 4)))
             (size (wal-u32 payload (+ offset 8)))
             (start (+ offset 12))
             (end (+ start size))
             (key (cons node block)))
        (when (or (zerop node) (gethash key seen))
          (error "invalid or duplicate vacuum WAL page identity"))
        (setf (gethash key seen) t)
        (if locations-p
            (let ((mode (nth-value 3 (wal-vacuum-redo-header payload start end limit))))
              (wal-map-vacuum-actions payload (+ start +wal-vacuum-redo-header-size+) end
                                      (floor (- +blcksz+ +size-of-page-header+) +size-of-item-id+)
                                      nil (eq mode :leaf))
              (push (list node block :main) images))
            (push (make-wal-page-image
                   :relfilenode node :block block :fork :main :provenance :maintenance
                   :page (wal-reconstruct-vacuum-page anchor-reader node block (wal-record-end record) payload
                                                      (make-page) start end limit))
                  images))
        (setf offset end)))
    (unless (= offset (length payload))
      (error "trailing bytes in vacuum WAL page record"))
    (nreverse images)))

(defun wal-record-page-locations (record)
  "Identify every touched page for rewind, including XID-free maintenance."
  (ecase (wal-record-type record)
    ((#.+wal-record-heap-claims+ #.+wal-record-page-inserts+) (wal-read-row-edits record :locations))
    (#.+wal-record-vacuum-pages+
     (wal-decode-vacuum-page-record record nil :locations-p t))
    (#.+wal-record-pages+
     (wal-read-page-image-record (wal-record-payload record) (wal-record-end record) 0 :locations))))

(defun wal-recovery-check-row-edits (record reader)
  "Check every edit and tie the batch to one committing FullXID.
Logical policy scans pass NIL. They need the writer and batch checks, while
physical replay and catalog history also verify both page fingerprints."
  (multiple-value-bind (images xid) (wal-read-row-edits record reader)
    (when (or *wal-recovery-vacuum-pages-seen-p* *wal-recovery-relation-resets*
              (and *wal-recovery-row-edit-xid* (/= xid *wal-recovery-row-edit-xid*)))
      (error "WAL row edit outside its writer's batch"))
    (setf *wal-recovery-row-edit-xid* xid)
    images))

(defun wal-recovery-decode-compact-pages (record anchor-reader &key logical-policy-only-p)
  "Validate a compact record within its batch. Only a logical policy
scan may omit the storage reader and check the record structure alone."
  (unless (or anchor-reader logical-policy-only-p)
    (error "compact WAL requires an authorized redo reader"))
  (wal-recovery-note-page-record)
  (cond ((= (wal-record-type record) +wal-record-vacuum-pages+)
         (unless (and (eql (wal-record-xid record) 0) (null *wal-recovery-row-edit-xid*))
           (error "unexpected transaction ID for compact vacuum WAL"))
         (prog1 (wal-decode-vacuum-page-record record anchor-reader :locations-p logical-policy-only-p)
           (setf *wal-recovery-vacuum-pages-seen-p* t)))
        ((wal-row-edit-record-p record)
         (wal-recovery-check-row-edits record (unless logical-policy-only-p anchor-reader)))
        (t (error "expected compact WAL page record"))))

(defun wal-recovery-stage-compact-page-record (record anchor-reader)
  (let ((lsn (wal-record-end record))
        (images (wal-recovery-decode-compact-pages record anchor-reader)))
    (if *wal-recovery-page-spool-enabled*
        (let ((event (wal-encode-page-images images lsn :borrowed-pages-p t :prefix-length 12)))
          (wal-set-u32 event 0 (wal-record-version record))
          (wal-set-u64 event 4 lsn)
          (wal-append-recovery-spool *wal-recovery-page-spool* event))
        (setf *wal-recovery-page-images*
              (nconc (nreverse images) *wal-recovery-page-images*))))
  (values))

(defun wal-recovery-policy-incarnation (state incarnation record completed-p)
  "Carry private FPW evidence across a completed CLOG reset's identity change.
The caller supplies COMPLETED-P only after a validated terminal closes its batch.
A completed type-5 reset must rotate storage; any other rotation is refused.
Return the rebound evidence and current token, or the unchanged pair."
  (let ((current *wal-storage-incarnation*))
    (cond
      ((and completed-p (= (wal-record-type record) +wal-record-clog-reset+))
       (when (eq current incarnation)
         (error "completed CLOG reset did not replace its storage identity"))
       (values (wal-fpw-rebind-incarnation state incarnation current) current))
      ((not (eq current incarnation))
       (error "WAL recovery storage changed outside a completed CLOG reset"))
      (t (values state incarnation)))))

(defun wal-verify-checkpoint-clog-extent ()
  "If pg_xact is short, require a reset after the checkpoint and return its end.
Only ordered redo can validate the whole batch. Until then suppress status
writes that would hide the short file on another startup after a crash."
  (let ((required (getf *wal-control-metadata* :checkpoint-clog-bytes)))
    (when (and required (< (or (clog-file-extent) 0) required))
      (let ((end nil))
        (wal-scan (lambda (record)
                    (when (and (> (wal-record-end record) *wal-checkpoint-lsn*)
                               (= (wal-record-type record) +wal-record-clog-reset+))
                      (wal-clog-reset-boundary record)
                      (setf end (wal-record-end record))
                      :stop)))
        (or end (error "transaction status file pg_xact is truncated (checkpoint requires ~d bytes)"
                       required))))))

(defun wal-make-anchor-batch-scanner (floor scan)
  "Seek from a proven record boundary before visiting a predecessor batch.
Like XLogFindNextRecord, never decode a pointer into arbitrary payload as a
record. Native records cannot span segments, so a segment begins at a record
boundary unless FLOOR excludes its prefix. Keep one verified end for nearby
forward requests. Rewind within the relevant segment for older batches.
The caller owns a stable prefix and SCAN must stop when its visitor says :STOP."
  (let ((cursor floor))
    (lambda (visitor batch-start)
      (let* ((origin (- batch-start (mod batch-start +wal-segment-size+)))
             (start (max floor origin (if (<= cursor batch-start) cursor 0))))
        (funcall scan
                 (lambda (record)
                   (setf cursor (wal-record-end record))
                   (cond ((>= (wal-record-start record) batch-start)
                          (funcall visitor record))
                         ((> cursor batch-start)
                          (error "WAL predecessor starts inside another record"))))
                 start)))))

(defun wal-make-startup-page-anchor-reader (limit-function)
  "Restrict predecessor lookup to the current local recovery storage and prefix."
  (let* ((incarnation *wal-storage-incarnation*)
         (timeline *wal-insert-timeline*)
         (namespace *wal-segment-namespace*)
         (checkpoint *wal-checkpoint-lsn*)
         (reader (wal-make-completed-page-anchor-reader
                  (wal-make-anchor-batch-scanner
                   checkpoint
                   (lambda (visitor start)
                     (wal-scan visitor start :end-lsn (funcall limit-function))))
                  :read-exact-record
                  (lambda (start end crc buffer)
                    (with-open-file (stream (wal-segment-path (floor start +wal-segment-size+)
                                                              timeline namespace)
                                            :element-type '(unsigned-byte 8))
                      (wal-read-primary-page-receipt stream start end crc buffer)))
                  :replay-limit limit-function)))
    (lambda (batch-start start end node fork block)
      (unless (and (eq incarnation *wal-storage-incarnation*)
                   (eql timeline *wal-insert-timeline*)
                   (eq namespace *wal-segment-namespace*)
                   (eql checkpoint *wal-checkpoint-lsn*)
                   (<= checkpoint batch-start)
                   (< batch-start start end)
                   (<= end (funcall limit-function) *wal-durable-lsn*))
        (error "WAL predecessor is outside authorized recovery WAL"))
      (funcall reader batch-start start end node fork block))))

(defun wal-recover ()
  "Redo durable complete batches before loading the catalog.
Validate logical status privately before each new terminal's redo. Carry private
FPW evidence to a new token only after a validated CLOG reset terminal closes its
batch; reject other storage rotations. Publish FPW and logical status only after
the full scan and CLOG sync succeed. The caller must exclude storage lifecycle
changes throughout. Return the greatest CLOG reset boundary replayed after
the checkpoint and the last applied terminal LSN. Each is NIL if absent.
A durable but unfinished batch never contributes to either position."
  (let* ((*wal-recovery-required-clog-reset* (wal-verify-checkpoint-clog-extent))
         (incarnation *wal-storage-incarnation*)
         (fpw-state (wal-fpw-state-from-checkpoint *wal-checkpoint-snapshot* incarnation))
         (logical-status (wal-logical-status-from-checkpoint *wal-checkpoint-snapshot*))
         (*wal-recovery-page-spool-enabled* t)
         (maximum (if (zerop *wal-checkpoint-lsn*)
                      +wal-empty-outcome-time+
                      (getf *wal-checkpoint-snapshot* :outcome-max-time)))
         (resource-record nil)
         (reset-boundary nil)
         (last-terminal nil)
         (anchor-limit nil)
         (anchor-incarnation nil)
         (*wal-recovery-page-anchor-reader* nil))
    (with-wal-replay-staging ()
      (wal-scan
       (lambda (record)
         (unless (eq incarnation *wal-storage-incarnation*)
           (error "WAL recovery storage changed before replay"))
         (let* ((new-p (> (wal-record-end record) *wal-checkpoint-lsn*))
                (terminal-p (wal-terminal-record-type-p (wal-record-type record)))
                (next-logical-status
                  (if (and new-p terminal-p)
                      (wal-logical-status-next logical-status record *wal-insert-timeline*)
                      logical-status)))
           (when (and new-p (= (wal-record-type record) +wal-record-checkpoint+))
             (let ((snapshot (wal-checkpoint-record-snapshot record)))
               (when (getf snapshot :logical-on-start-lsn)
                 (timeline-check-resource-origin
                  snapshot (timeline-read-history *wal-insert-timeline*)))))
           (when (and new-p (wal-compact-page-record-p record))
             (setf anchor-limit (wal-record-start record))
             (unless (and *wal-recovery-page-anchor-reader*
                          (eq anchor-incarnation *wal-storage-incarnation*))
               (setf anchor-incarnation *wal-storage-incarnation*
                     *wal-recovery-page-anchor-reader*
                     (wal-make-startup-page-anchor-reader (lambda () anchor-limit)))))
           (when (and new-p terminal-p)
             (setf maximum (wal-next-outcome-time maximum record)))
           (wal-replay-record record)
           (multiple-value-setq (fpw-state incarnation)
             (wal-recovery-policy-incarnation
              fpw-state incarnation record
              (and new-p terminal-p (not *wal-recovery-group-active*))))
           (when new-p
             (when (= (wal-record-type record) +wal-record-parameter-change+)
               (setf resource-record record))
             (when (and terminal-p (not *wal-recovery-group-active*))
               (when (= (wal-record-type record) +wal-record-clog-reset+)
                 (let ((boundary (wal-clog-reset-boundary record)))
                   (setf reset-boundary (max boundary (or reset-boundary 0)))))
               (setf fpw-state (wal-fpw-state-next
                                fpw-state record *wal-insert-timeline* incarnation)
                     logical-status next-logical-status
                     last-terminal (wal-record-end record))))))))
    (when (and *wal-recovery-required-clog-reset* (null reset-boundary))
      (error "WAL recovery did not reach the required CLOG reset"))
    (when resource-record
      (with-wal-critical (wal-recover-resource-parameters resource-record)))
    (clog-fsync)
    (with-wal-critical
      (wal-fpw-install-recovered-state fpw-state incarnation)
      (wal-install-recovered-logical-policy logical-status incarnation)
      (setf *wal-outcome-max-time* maximum))
    (values reset-boundary last-terminal)))
