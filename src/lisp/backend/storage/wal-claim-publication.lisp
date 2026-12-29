;;;; Certification of sparse heap changes during WAL publication.
(in-package #:pg)

;; Under *wal-lock*, remember only addresses and page fingerprints. WAL
;; is the sole source of recovery bytes. Missing evidence costs a full
;; image. Each batch can contribute at most one replay directory's worth
;; of record addresses and no batch containing compact redo can qualify.
(defconstant +wal-claim-anchor-limit+ 4096)

(defstruct wal-claim-directory
  (incarnation *wal-storage-incarnation*)
  (timeline *wal-insert-timeline*)
  (namespace *wal-segment-namespace*)
  (floor *wal-checkpoint-lsn*)
  (records (make-hash-table :test #'eql)))

(defstruct wal-claim-anchor batch start end terminal identities)

(defstruct wal-claim-write records xid start pending)

(defun wal-begin-claim-write (xid start keys)
  "Use the primary's receipt directory only for its current WAL prefix.
A new checkpoint, lineage or storage lifetime discards all hints."
  (let ((owner (wal-transaction-buffers-under-lock)))
    (when (and owner keys)
      (let ((directory (wal-transaction-buffers-anchor-directory owner)))
        (unless (and directory (eq *wal-storage-incarnation* (wal-claim-directory-incarnation directory))
                     (eq *wal-segment-namespace* (wal-claim-directory-namespace directory))
                     (eql *wal-insert-timeline* (wal-claim-directory-timeline directory))
                     (eql *wal-checkpoint-lsn* (wal-claim-directory-floor directory)))
          (setf directory (make-wal-claim-directory)
                (wal-transaction-buffers-anchor-directory owner) directory))
        (make-wal-claim-write :records (wal-claim-directory-records directory) :xid xid :start start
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
  (when (and write (not (eq (wal-claim-write-pending write) :skip)))
    (let ((records (wal-claim-write-records write))
          (pending (wal-claim-write-pending write)))
      (when (> (+ (hash-table-count records) (length pending)) +wal-claim-anchor-limit+)
        (clrhash records))
      (dolist (anchor pending)
        (setf (wal-claim-anchor-terminal anchor) terminal
              (gethash (wal-claim-anchor-end anchor) records) anchor)))))

(defun wal-claim-writer-p (key xid)
  "Require exactly one FullXID and the row marker. Private batch merging
can reverse their order. A zero marker would mean uncertified writes."
  (let ((xids (gethash key *wal-page-cache-xids*)))
    (and (consp xids) (consp (cdr xids)) (null (cddr xids))
         (or (and (eql (first xids) xid) (eql (second xids) 1))
             (and (eql (first xids) 1) (eql (second xids) xid))))))

(defun wal-find-claim-anchor (write key claim)
  (let ((anchor (gethash (wal-heap-claim-end claim) (wal-claim-write-records write))))
    (when (and anchor (<= *wal-checkpoint-lsn* (wal-claim-anchor-batch anchor))
               (<= (wal-claim-anchor-terminal anchor) *wal-durable-lsn* (wal-claim-write-start write))
               (eq (second key) :main) (wal-claim-writer-p key (wal-claim-write-xid write)))
      (let ((ids (wal-claim-anchor-identities anchor)))
        (loop for i from 0 below (length ids) by 3
              when (and (= (aref ids i) (first key))
                        (= (aref ids (+ i 1)) (third key))
                        (= (aref ids (+ i 2)) (wal-heap-claim-crc claim)))
                return anchor)))))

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
    (setf (wal-claim-write-pending write) :skip)
    (cons size (nreverse entries))))

(defun wal-append-claim-record (write keys spool)
  "Emit the captured header edits without rereading spilled page bodies.
The same sealed record drives local apply from the owner's dirty versions."
  (let ((plan (wal-plan-claim-record write keys)))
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

(defun wal-visit-claim-receipt (event pages visitor scratch)
  "Use the sealed WAL record to name pages still owned by this transaction.
Preflight checks the receipt against the version captured at staging. Apply
verifies the dirty bytes before handing a complete record to the write path."
  (unless pages (error "compact WAL receipt without transaction pages"))
  (let* ((record (wal-decode-record event (wal-u64 event 12) :borrow-payload-p t))
         (lsn (wal-record-end record)))
    (unless (= (wal-record-type record) +wal-record-heap-claims+)
      (error "unexpected record in primary WAL spool"))
    (let ((spans (wal-read-heap-claims record :locations)))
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
                   (setf (fourth span) offset))))
      (when visitor (funcall visitor spans scratch))))
  scratch)
