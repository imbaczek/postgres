;;;; Page order and record sizing, reset records and contributor bookkeeping.

(in-package #:pg)

(defun wal-primary-page-keys (&optional excluded-relfilenodes)
  "Plan a deterministic cache traversal without copying page contents."
  (let ((keys nil))
    (maphash (lambda (key page)
               (declare (ignore page))
               (unless (member (first key) excluded-relfilenodes :test #'eql)
                 (push key keys)))
             *wal-page-cache*)
    (sort keys
          (lambda (a b)
            (cond ((/= (first a) (first b)) (< (first a) (first b)))
                  ((/= (wal-page-fork-id (second a)) (wal-page-fork-id (second b)))
                   (< (wal-page-fork-id (second a)) (wal-page-fork-id (second b))))
                  (t (< (third a) (third b))))))))

(defun wal-primary-page-key-image-size (key)
  (let* ((xids (gethash key *wal-page-cache-xids*))
         (size (+ 12 +blcksz+ 4 (* 8 (count-if (lambda (xid) (>= xid 3)) xids)))))
    (when (> (+ +wal-header-size+ 4 size) +wal-segment-size+)
      (error "WAL page image has too many transaction contributors"))
    size))

(defconstant +wal-transaction-images-per-record+ 16
  "Keep full transaction records near 128 KiB so successive commits can
reuse their payloads even when the number of modified pages varies.")

(defconstant +wal-primary-page-spool-prefix-size+ +wal-header-size+
  "Reserve the WAL header first, then reuse its bytes for spool version and end LSN.")

(defun map-wal-primary-page-key-chunks (keys function &optional transaction-p)
  "Return the full-image spool byte and record counts, visiting each chunk
when FUNCTION is supplied. A sizing pass never copies list spines. The final
chunk shares KEYS, so callbacks must treat every list as read only.
TRANSACTION-P selects the smaller transaction record limit. Contributor data
and the WAL header count toward the segment limit in both modes."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (let ((start keys) (count 0) (bytes 0) (total 0) (records 0)
                     (limit (if transaction-p +wal-transaction-images-per-record+ +wal-max-page-images-per-record+)))
    (declare (type fixnum count bytes limit))
    (flet ((finish-chunk (tail)
             (when function (funcall function (if tail (ldiff start tail) start) bytes))
             (incf total (+ +wal-primary-page-spool-prefix-size+ 4 bytes))
             (incf records)))
      (loop for tail on keys
            for size of-type fixnum = (wal-primary-page-key-image-size (first tail))
            do (when (and (plusp count)
                          (or (>= count limit)
                              (> (+ +wal-header-size+ 4 bytes size) +wal-segment-size+)))
                 (finish-chunk tail)
                 (setf start tail count 0 bytes 0))
               (incf count)
               (incf bytes size))
      (when start (finish-chunk nil)))
    (values total records)))

(defun wal-primary-preflight-page-keys (keys)
  "Reject a too-large individual image before the batch begins."
  (dolist (key keys) (wal-primary-page-key-image-size key))
  (values))

(defun wal-encode-relation-reset (relfilenode fork)
  (unless (typep relfilenode '(integer 1 4294967295))
    (error "invalid relation reset identity"))
  (let ((payload (make-array 8 :element-type '(unsigned-byte 8) :initial-element 0)))
    (wal-set-u32 payload 0 relfilenode)
    (wal-set-u32 payload 4 (ecase fork (:main 0) (:visibility 1)))
    payload))

(defun wal-decode-relation-reset (record)
  (let ((payload (wal-record-payload record)))
    (unless (and (= (wal-record-version record) +wal-version+)
                 (= (length payload) 8)
                 (plusp (wal-u32 payload 0))
                 (<= (wal-u32 payload 4) 1)
                 (typep (wal-record-xid record) '(integer 3 18446744073709551615))
                 (>= (logand (wal-record-xid record) #xffffffff) 3))
      (error "invalid relation reset WAL record"))
    (list (wal-u32 payload 0) (if (zerop (wal-u32 payload 4)) :main :visibility))))

(defun wal-apply-relation-resets (resets)
  (dolist (reset resets)
    (smgr-reset-fork (first reset) (second reset)))
  (values))

(defun wal-forget-xid-under-xid-lock (xid)
  "Remove XID's retained WAL position while the caller holds *XID-LOCK*."
  (remhash xid *wal-xid-first-lsn*)
  (values))

(defun wal-slot-record-xid-batch-under-wal-lock (xid first-lsn)
  (maphash (lambda (name slot)
             (declare (ignore name))
             (when (and (wal-logical-slot-p slot) (not (eq (wal-replication-slot-wal-status slot) :lost)))
               (let ((pending (wal-replication-slot-pending-xids slot)))
                 (unless (gethash xid pending)
                   (setf (gethash xid pending) (cons first-lsn nil))))))
           *wal-replication-slots*)
  (values))

(defun wal-slot-seed-active-xids-under-wal-lock (slot active-xids)
  (unless (wal-logical-slot-p slot) (return-from wal-slot-seed-active-xids-under-wal-lock (values)))
  (sb-thread:with-mutex (*xid-lock*)
    (dolist (xid active-xids)
      (let ((first-lsn (gethash xid *wal-xid-first-lsn*)))
        (when first-lsn
          (setf (gethash xid (wal-replication-slot-pending-xids slot))
                (cons first-lsn nil))))))
  (values))

(defun wal-slot-record-xid-commit-under-wal-lock (xid commit-lsn)
  (maphash (lambda (name slot)
             (declare (ignore name))
             (when (wal-logical-slot-p slot)
               (let ((entry (gethash xid (wal-replication-slot-pending-xids slot))))
                 (when entry (setf (cdr entry) commit-lsn)))))
           *wal-replication-slots*)
  (values))

(defun wal-record-active-page-contributor (xid batch-start-lsn)
  "Keep the earliest batch for an active contributor under the WAL and XID locks."
  (when (member xid *active-xids* :test #'eql)
    (let ((first-lsn (or (gethash xid *wal-xid-first-lsn*)
                         (setf (gethash xid *wal-xid-first-lsn*) batch-start-lsn))))
      (wal-slot-record-xid-batch-under-wal-lock xid first-lsn))))

(defun wal-record-page-xids-at-batch-start (images batch-start-lsn)
  "Retain the first batch position for each active page contributor in IMAGES.

Call with *WAL-LOCK* held. The WAL->XID order matches commit publication and
the snapshot boundary capture path. PostgreSQL's logical decoding similarly
keeps transaction state until commit records establish which changes belong to
the transaction (see SnapBuildCommitTxn and CreateInitDecodingContext)."
  (let ((xids (remove-duplicates
               (loop for image in images
                     append (wal-page-image-xids image))
               :test #'eql)))
    (when xids
      (sb-thread:with-mutex (*xid-lock*)
        (dolist (xid xids)
          (wal-record-active-page-contributor xid batch-start-lsn))))
    (values)))

(defun wal-primary-record-page-xids (keys batch-start-lsn)
  "Record each contributor once. A single writer needs no deduplication table."
  (let ((first-xid nil) (other-xids nil))
    (dolist (key keys)
      (dolist (xid (gethash key *wal-page-cache-xids*))
        (when (>= xid 3)
          (cond ((null first-xid) (setf first-xid xid))
                ((/= first-xid xid)
                 (unless other-xids (setf other-xids (make-hash-table :test #'eql)))
                 (setf (gethash xid other-xids) t))))))
    (when first-xid
      (sb-thread:with-mutex (*xid-lock*)
        (wal-record-active-page-contributor first-xid batch-start-lsn)
        (when other-xids
          (maphash (lambda (xid present)
                     (declare (ignore present))
                     (wal-record-active-page-contributor xid batch-start-lsn))
                   other-xids)))))
  (values))

(defun wal-apply-page-images (images &key split-p fault-on-first-write)
  (let ((paused nil))
    (loop for image in images
          do (smgr-write (wal-page-image-relfilenode image)
                         (wal-page-image-block image)
                         (wal-page-image-page image)
                         (wal-page-image-fork image))
             (when (and (not paused)
                        fault-on-first-write split-p
                        (or (and *wal-test-pause-relfilenode*
                                 (eql *wal-test-pause-relfilenode*
                                      (wal-page-image-relfilenode image))
                                 (plusp (wal-page-image-block image)))
                            (null *wal-test-pause-relfilenode*)))
               (setf paused t)
               (wal-test-pause :after-btree-split-page-write))))
  (values))

(defun wal-clog-reset-boundary (record)
  "A CLOG reset carries the first unused FullXID in both header and payload.
Check their agreement before allowing this record to justify a short pg_xact."
  (let ((payload (wal-record-payload record))
        (boundary (wal-record-xid record)))
    (unless (and (= (length payload) 8)
                 (wal-normal-transaction-xid-p boundary)
                 (= boundary (wal-u64 payload 0)))
      (error "invalid WAL CLOG reset boundary"))
    boundary))
