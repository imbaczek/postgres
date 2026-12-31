;;;; Recovery of logical event batches with commit and abort boundaries.

(in-package #:pg)

(defun wal-recovery-reset-logical-change-batch ()
  (when (and (logical-fragment-batch-p *wal-recovery-logical-xid*)
             (logical-fragment-batch-validate-only *wal-recovery-logical-xid*)
             (logical-fragment-batch-assembler *wal-recovery-logical-xid*))
    (logical-close-recovery-assembler
     (logical-fragment-batch-assembler *wal-recovery-logical-xid*)))
  (setf *wal-recovery-logical-xid* nil
        *wal-recovery-logical-chunk-count* nil
        *wal-recovery-logical-next-chunk* 0
        *wal-recovery-logical-bytes* 0)
  (values))

(defun wal-recovery-accept-logical-change-chunk (record)
  (unless *wal-recovery-group-active*
    (error "logical row changes appear outside a WAL batch"))
  (if (logical-fragment-payload-p (wal-record-payload record))
      (let ((batch (or *wal-recovery-logical-xid*
                       (make-logical-fragment-batch +max-logical-wal-event-bytes+))))
        (unless (logical-fragment-batch-p batch)
          (error "logical WAL batch mixes fragment and legacy records"))
        ;; The staging cleanup must own BATCH before it can acquire a file.
        (setf *wal-recovery-logical-xid* batch)
        (logical-fragment-batch-accept batch (wal-record-xid record) (wal-record-payload record)
                                       :validate-only t)
        (setf *wal-recovery-logical-chunk-count* (logical-fragment-batch-count batch)
              *wal-recovery-logical-next-chunk* (logical-fragment-batch-next batch)
              *wal-recovery-logical-bytes*
              (logical-recovery-assembler-bytes (logical-fragment-batch-assembler batch))))
      (progn
        (when (logical-fragment-batch-p *wal-recovery-logical-xid*)
          (error "logical WAL batch mixes fragment and legacy records"))
        (multiple-value-bind (xid count next-index change-bytes)
            (wal-advance-logical-change-chunk
             record *wal-recovery-logical-xid* *wal-recovery-logical-chunk-count*
             *wal-recovery-logical-next-chunk* *wal-recovery-logical-bytes*)
          (setf *wal-recovery-logical-xid* xid
                *wal-recovery-logical-chunk-count* count
                *wal-recovery-logical-next-chunk* next-index
                *wal-recovery-logical-bytes* change-bytes))))
  (values))

(defun wal-recovery-finish-logical-change-batch (xid &optional catalog-transaction-p)
  (when *wal-recovery-logical-chunk-count*
    (if (logical-fragment-batch-p *wal-recovery-logical-xid*)
        (logical-fragment-batch-finish *wal-recovery-logical-xid* xid catalog-transaction-p)
        (unless (and (= xid *wal-recovery-logical-xid*)
                     (= *wal-recovery-logical-next-chunk*
                        *wal-recovery-logical-chunk-count*))
          (error "logical WAL chunks do not match their commit record"))))
  (wal-recovery-reset-logical-change-batch))
