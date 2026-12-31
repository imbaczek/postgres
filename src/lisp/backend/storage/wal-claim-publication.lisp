;;;; Certification of sparse heap changes during WAL publication.
(in-package #:pg)

;; Publish receipts only from batches of full images.

;; The one exception is an ordinary commit with separate heap claims.
;; Its full images qualify after recovery verifies the sibling records and
;; their writer. The claims themselves can never supply an image.

;; A batch with compact records does not normally supply predecessor images.

(defconstant +wal-claim-anchor-limit+ 4096
  "Maximum number of transaction-sized records in the primary directory.")

;; Maintenance batches use the stricter rule below.

;; Under *wal-lock*, remember only addresses and page fingerprints. WAL
;; is the sole source of recovery bytes. Missing evidence costs a full
;; image. Each batch can contribute at most one replay directory's worth
;; of record addresses and no batch containing compact redo can qualify.
(defstruct wal-claim-directory
  (incarnation *wal-storage-incarnation*)
  (timeline *wal-insert-timeline*)
  (namespace *wal-segment-namespace*)
  (floor *wal-checkpoint-lsn*)
  (records (make-hash-table :test #'eql))
  (charge 0)
  (claims (make-hash-table :test #'eql))
  (ranges (make-hash-table :test #'eql))
  ;; Bounded insert hints retain no page vectors. An index collision
  ;; discards only an opportunity to use the smaller record.
  (inserts (make-array 512 :initial-element nil))
  ;; Only the current append may borrow these bytes under *WAL-LOCK*.
  insert-buffer)

(defstruct wal-claim-anchor batch start end terminal identities)

(defstruct wal-claim-write directory xid start pending)

(defun wal-current-claim-directory ()
  "Read primary hints only in the same checkpoint, lineage and storage lifetime."
  (let* ((owner (wal-transaction-buffers-under-lock))
         (directory (when owner (wal-transaction-buffers-anchor-directory owner))))
    (when (and directory (eq *wal-storage-incarnation* (wal-claim-directory-incarnation directory))
               (eq *wal-segment-namespace* (wal-claim-directory-namespace directory))
               (eql *wal-insert-timeline* (wal-claim-directory-timeline directory))
               (eql *wal-checkpoint-lsn* (wal-claim-directory-floor directory)))
      directory)))

(defun wal-begin-claim-write (xid start keys)
  "Use the primary's receipt directory only for its current WAL prefix.
With no XID, collect full images without emitting heap claims."
  (let ((owner (wal-transaction-buffers-under-lock)))
    (when (and owner keys)
      (let ((directory (or (wal-current-claim-directory)
                           (setf (wal-transaction-buffers-anchor-directory owner)
                                 (make-wal-claim-directory)))))
        (make-wal-claim-write :directory directory :xid xid :start start
                              :pending (when (> (length keys) (* +wal-transaction-images-per-record+
                                                                 +wal-anchor-record-address-limit+))
                                         :skip))))))

(defun wal-note-claim-anchor (write keys start end event)
  "Keep node, block and stamped CRC32C for each full image in this record.
The record has no authority until its own terminal is published and flushed."
  (unless (eq :skip (wal-claim-write-pending write))
    (let ((ids (make-array (* 3 (length keys)) :element-type '(unsigned-byte 32)))
          (pos 0))
      (wal-map-stamped-primary-page-spans
       event +wal-primary-page-spool-prefix-size+
       (lambda (begin limit)
         (destructuring-bind (node fork block) (pop keys)
           (setf (aref ids pos) (if (eq fork :main) node 0)
                 (aref ids (+ pos 1)) block
                 (aref ids (+ pos 2)) (wal-crc32 event begin limit))
           (incf pos 3))))
      (push (make-wal-claim-anchor :batch (wal-claim-write-start write)
                                   :start start :end end :identities ids)
            (wal-claim-write-pending write)))))

(defun wal-publish-claim-anchors (write terminal)
  "Charge larger catalog records in units of transaction records, so
neither the number of addresses nor the total fingerprint storage grows."
  (when (and write (not (eq (wal-claim-write-pending write) :skip)))
    (let* ((directory (wal-claim-write-directory write))
           (records (wal-claim-directory-records directory))
           (pending (wal-claim-write-pending write))
           (cost (loop for anchor in pending
                       sum (ceiling (length (wal-claim-anchor-identities anchor))
                                    (* 3 +wal-transaction-images-per-record+)))))
      (when (and (<= cost +wal-claim-anchor-limit+)
                 (<= (length pending) +wal-anchor-record-address-limit+))
        (when (> (+ (wal-claim-directory-charge directory) cost) +wal-claim-anchor-limit+)
          (clrhash records)
          (setf (wal-claim-directory-charge directory) 0))
        (incf (wal-claim-directory-charge directory) cost)
        (dolist (anchor pending)
          (setf (wal-claim-anchor-terminal anchor) terminal
                (gethash (wal-claim-anchor-end anchor) records) anchor))))))

(defun wal-claim-writer-p (key xid)
  "Require exactly one FullXID and the row marker. Private batch merging
can reverse their order. A zero marker would mean uncertified writes."
  (let ((xids (gethash key *wal-page-cache-xids*)))
    (and (consp xids) (consp (cdr xids)) (null (cddr xids))
         (or (and (eql (first xids) xid) (eql (second xids) 1))
             (and (eql (first xids) 1) (eql (second xids) xid))))))

(defun wal-full-image-identity (records node block end)
  "Return the durable record and its stored fingerprint for this main-fork page.
A caller with borrowed bytes need not checksum a page whose image is gone."
  (let ((anchor (gethash end records)))
    (when (and anchor (<= *wal-checkpoint-lsn* (wal-claim-anchor-batch anchor))
               (<= (wal-claim-anchor-terminal anchor) *wal-durable-lsn*))
      (let ((ids (wal-claim-anchor-identities anchor)))
        (declare (type (simple-array (unsigned-byte 32) (*)) ids)
                 (type (unsigned-byte 32) node block)
                 (optimize (speed 3)))
        (loop for i fixnum from 0 below (length ids) by 3
              when (and (= (aref ids i) node) (= (aref ids (+ i 1)) block))
                return (values anchor (aref ids (+ i 2))))))))

(defun wal-matching-full-anchor (records node block end crc)
  "Find a durable full image of this exact main-fork page."
  (multiple-value-bind (anchor expected) (wal-full-image-identity records node block end)
    (when (and anchor (= expected crc)) anchor)))

(defun wal-find-claim-anchor (write key claim)
  (when (and (eq (second key) :main)
             (<= *wal-durable-lsn* (wal-claim-write-start write))
             (wal-claim-writer-p key (wal-claim-write-xid write)))
    (wal-matching-full-anchor (wal-claim-directory-records (wal-claim-write-directory write)) (first key) (third key)
                              (wal-heap-claim-end claim) (wal-heap-claim-crc claim))))

(defun wal-plan-claim-record (write keys)
  "Retain the ordinary spool chunk boundaries for admission accounting.
A mixed chunk falls back to one full image record."
  (let ((size (+ +wal-header-size+ +wal-claim-record-header+))
        (entries nil))
    (dolist (key keys)
      (let* ((reference (gethash key *wal-page-cache*))
             (claim (and (wal-dirty-reference-p reference) (wal-dirty-reference-redo-source reference)))
             (anchor (and (wal-heap-claim-p claim) (wal-find-claim-anchor write key claim))))
        (unless anchor (return-from wal-plan-claim-record nil))
        (incf size (wal-claim-encoded-size claim))
        (push (cons reference anchor) entries)))
    (cons size (nreverse entries))))

(defun wal-append-claim-record (write keys spool)
  "Emit the captured header edits without rereading spilled page bodies.
The same sealed record drives local apply from the owner's dirty versions."
  (let ((plan (and (wal-claim-write-xid write) (wal-plan-claim-record write keys))))
    (when plan
      (let* ((size (car plan))
             (bytes (make-array size :element-type '(unsigned-byte 8)))
             (pos (+ +wal-header-size+ +wal-claim-record-header+)))
        (wal-set-u32 bytes +wal-header-size+ (length keys))
        (wal-set-u64 bytes (+ +wal-header-size+ 4) (wal-claim-write-xid write))
        (loop for key in keys for (ref . anchor) in (cdr plan)
              do (setf pos (wal-encode-heap-claim bytes pos (first key) (third key)
                                                  (wal-claim-anchor-batch anchor)
                                                  (wal-claim-anchor-start anchor)
                                                  (wal-dirty-reference-redo-source ref)
                                                  (wal-dirty-reference-checksum ref))))
        (assert (= pos size))
        (wal-append-record +wal-record-heap-claims+ 0 bytes +wal-header-size+ size t)
        (logical-spool-append spool bytes :resident-prefix-bytes *wal-transaction-spool-memory-bytes*)
        t))))

(defstruct wal-prune-source node block crc base-end base-crc)

(defun wal-note-prune-sources (directory end claims)
  "Keep stamped claims by record end. Each relation's range lets VACUUM
predict pruning without a shared lookup on every clean page. Neither bound
certifies an edit. WAL-PACKED-VACUUM-BASE checks the exact page under lock."
  (let ((records (wal-claim-directory-claims directory))
        (ranges (wal-claim-directory-ranges directory)))
    (when (>= (hash-table-count records) +wal-claim-anchor-limit+)
      (clrhash records)
      (clrhash ranges))
    (setf (gethash end records) claims)
    ;; Pages in a receipt are ordered by relation, fork and block.
    (loop with previous = nil
          for claim in claims
          for node = (wal-prune-source-node claim)
          unless (eql previous node)
            do (let ((range (gethash node ranges)))
                 (if range
                     (setf (cdr range) end)
                     (setf (gethash node ranges) (cons end end))))
               (setf previous node))))

(defun wal-prune-source-range (node)
  "Take a private copy. The primary can extend or discard the live range."
  (with-wal-page-state-lock
    (let* ((directory (wal-current-claim-directory))
           (range (and directory (gethash node (wal-claim-directory-ranges directory)))))
      (when range (cons (car range) (cdr range))))))

(defun wal-packed-vacuum-base (node block source)
  "Return the original full image behind SOURCE's last heap claim.
Only a compaction that discarded every tuple with nonzero xmax can use
this image. A claim sets a nonzero xmax and changes no bytes outside
those tuple headers. The surviving items therefore match the full image."
  (let* ((directory (wal-current-claim-directory))
         (end (page-u64 source +pd-lsn-off+))
         (claims (and directory (<= end *wal-durable-lsn*)
                      (gethash end (wal-claim-directory-claims directory)))))
    (dolist (entry claims)
      (when (and (= node (wal-prune-source-node entry)) (= block (wal-prune-source-block entry))
                 (= (wal-prune-source-crc entry) (wal-crc32 source)))
        (let* ((crc (wal-prune-source-base-crc entry))
               (anchor (wal-matching-full-anchor
                        (wal-claim-directory-records directory) node block
                        (wal-prune-source-base-end entry) crc)))
          (when (and anchor (< (wal-claim-anchor-terminal anchor) end))
            (return (values anchor crc))))))))

(defun wal-visit-claim-receipt (event pages visitor scratch)
  "Use the sealed WAL record to name pages still owned by this transaction.
Preflight checks the receipt against the version captured at staging. Apply
verifies the dirty bytes before handing a complete record to the write path."
  (unless pages (error "compact WAL receipt without transaction pages"))
  (let* ((record (wal-decode-record event (wal-u64 event 12) :borrow-payload-p t))
         (lsn (wal-record-end record)))
    (unless (= (wal-record-type record) +wal-record-heap-claims+)
      (error "unexpected record in primary WAL spool"))
    (let* ((spans (wal-read-row-edits record :locations))
           (directory (when (and visitor (sb-thread:holding-mutex-p *wal-lock*))
                        (wal-current-claim-directory)))
           (claims nil))
      (unless (<= (length spans) +wal-transaction-images-per-record+)
        (error "oversized WAL heap claim receipt"))
      (when (and visitor (not scratch))
        (setf scratch (make-array (* +wal-transaction-images-per-record+ +blcksz+)
                                  :element-type '(unsigned-byte 8))))
      (loop for span in spans
            for (node block fork crc) = span
            for offset from 0 by +blcksz+
            do (let* ((key (wal-page-key node block fork))
                      (ref (gethash key pages)))
                 (declare (dynamic-extent key))
                 (unless (and (wal-dirty-reference-p ref)
                              (wal-heap-claim-p (wal-dirty-reference-redo-source ref))
                              (eql crc (wal-dirty-reference-checksum ref)))
                   (error "missing dirty version for WAL heap claim"))
                 (when visitor
                   (wal-copy-dirty-page-into key ref scratch offset)
                   ;; The spill reader already checks the same checksum.
                   (when (and (wal-dirty-reference-page ref)
                              (/= crc (wal-dirty-checksum key scratch offset)))
                     (error "WAL heap claim changed before apply"))
                   (wal-stamp-page scratch lsn node block fork offset (+ offset +blcksz+))
                   (when directory
                     (let ((claim (wal-dirty-reference-redo-source ref)))
                       (push (make-wal-prune-source
                              :node node :block block :crc (wal-crc32 scratch offset (+ offset +blcksz+))
                              :base-end (wal-heap-claim-end claim) :base-crc (wal-heap-claim-crc claim))
                             claims)))
                   (setf (fourth span) offset))))
      (when visitor (funcall visitor spans scratch))
      ;; Only durable apply, never preflight, can supply a stamped result.
      ;; Like the full-image directory this retains only bounded metadata.
      (when claims (wal-note-prune-sources directory lsn claims))))
  scratch)
