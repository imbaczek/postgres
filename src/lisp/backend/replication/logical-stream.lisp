;;;; Consume a logical slot through a verified cursor or retained WAL scan.

(in-package #:pg)

(declaim (ftype function logical-wal-cursor-next logical-wal-cursor-check-scope
                logical-slot-wal-start-proven-p call-with-logical-slot-wal-cursor-from-scan))

(defun wal-logical-reader-next-record (scan cursor)
  "Read the next ordinary record. Logical cursors consume checked end-of-recovery
metadata; the legacy scan path rejects it."
  (if (null cursor)
      (wal-retained-slot-scan-next scan)
      (loop
        (multiple-value-bind (record bytes owner carrier kind) (logical-wal-cursor-next cursor)
          (declare (ignore bytes owner carrier))
          (unless record (return nil))
          (ecase kind
            (:ordinary (return record))
            (:end-of-recovery))))))

(defun wal-logical-slot-read-transactions-from-scan
    (scan max-transactions max-bytes max-scan-bytes
     &key cursor (output-start (wal-retained-slot-scan-start scan)) allow-filter)
  "Read complete batches and return transactions, progress, exhaustion and the
last finished terminal and complete catalog horizon evidence in reverse WAL order.  Replay before OUTPUT-START validates independently
within the frozen horizon.  MAX-SCAN-BYTES is a soft forward limit measured
from OUTPUT-START to completed ordinary batch progress, including WAL without
rows; it is not a cap on total decoding. Check limits at completed batches
and leave an incomplete tail invisible."
  (let* ((start-lsn output-start)
         (end-lsn (wal-retained-slot-scan-end scan))
         (boundary-proven (or allow-filter (= start-lsn (wal-retained-slot-scan-start scan)))))
    (when (= (wal-retained-slot-scan-start scan) end-lsn)
      (return-from wal-logical-slot-read-transactions-from-scan
        (values '() start-lsn t nil)))
    (let ((*wal-recovery-reservation-batch-clean-p* nil)
          (state (make-logical-reader-state :database-oid (wal-retained-slot-scan-database scan)))
          (transaction-count 0) (change-bytes 0) (progress-lsn start-lsn) (finished-terminal nil)
          (catalog-evidence nil) (catalog-evidence-count 0)
          (track-catalog (equal (wal-retained-slot-scan-plugin scan) "pgoutput")))
      (unwind-protect
           (progn
             (loop for record = (wal-logical-reader-next-record scan cursor)
                   while record do
                     (wal-note-recovery-batch-record record)
                     (let ((record-type (wal-record-type record)))
                       (cond
                         ((= record-type +wal-record-batch-start+)
                          (wal-logical-reader-start-batch state))
                         ((= record-type +wal-record-logical-changes+)
                          (wal-logical-reader-add-chunk state record))
                         ((= record-type +wal-record-logical-catalog-event+)
                          (wal-logical-reader-add-catalog-event state record))
                         ((= record-type +wal-record-catalog-chunk+)
                          (wal-logical-reader-note-catalog-chunk state record))
                         ((wal-terminal-record-type-p record-type)
                          (let* ((emit (> (wal-record-end record) start-lsn))
                                 (has-changes
                                   (and (member record-type
                                                (list +wal-record-commit+ +wal-record-catalog+
                                                      +wal-record-catalog-commit+
                                                      +wal-record-catalog-transaction-commit+))
                                        (wal-logical-reader-has-database-changes-p state)))
                                 (batch-bytes (logical-reader-state-change-bytes state)))
                            (when (and emit (not boundary-proven))
                              (error "requested position is not a completed logical WAL boundary"))
                            (when (and emit has-changes (plusp transaction-count)
                                       (or (>= transaction-count max-transactions)
                                           (> (+ change-bytes batch-bytes) max-bytes)))
                              (return-from wal-logical-slot-read-transactions-from-scan
                                (values (nreverse (logical-reader-state-transactions state))
                                        progress-lsn nil finished-terminal catalog-evidence)))
                            (let ((xmin (wal-logical-reader-finish-batch state record emit)))
                              (when (and emit xmin track-catalog)
                                (push (cons (wal-record-end record) xmin) catalog-evidence)
                                (incf catalog-evidence-count)))
                            (setf finished-terminal (wal-record-end record))
                            (when (= (wal-record-end record) start-lsn)
                              (setf boundary-proven t))
                            (when emit
                              (setf progress-lsn (wal-record-end record))
                              (when has-changes
                                (incf transaction-count)
                                (incf change-bytes batch-bytes))
                              (when (or (>= transaction-count max-transactions)
                                        (>= change-bytes max-bytes)
                                        (>= catalog-evidence-count 64)
                                        (>= (- progress-lsn start-lsn) max-scan-bytes))
                                (return-from wal-logical-slot-read-transactions-from-scan
                                  (values (nreverse (logical-reader-state-transactions state))
                                          progress-lsn nil finished-terminal catalog-evidence)))))))))
             (unless boundary-proven
               (error "requested position is not a completed logical WAL boundary"))
             (values (nreverse (logical-reader-state-transactions state)) progress-lsn t finished-terminal catalog-evidence))
        (wal-logical-reader-reset-batch state nil)))))

(defun wal-logical-slot-read-transactions-from-cursor
    (scan requested allow-filter max-transactions max-bytes max-scan-bytes)
  "Read with a fresh cursor scope and certify only a returned finished prefix.
Recheck the scope before certification. Cursor position, an unaligned filter
baseline and end-of-recovery alone do not establish a continuation."
  (multiple-value-bind (owner role)
      (sb-thread:with-mutex (*wal-lock*) (logical-slot-wal-scan-start-position scan))
    (call-with-logical-slot-wal-cursor-from-scan
     scan owner role
     (lambda (cursor source)
       (multiple-value-bind (transactions progress exhausted finished-terminal catalog-evidence)
           (wal-logical-slot-read-transactions-from-scan
            scan max-transactions max-bytes max-scan-bytes
            :cursor cursor :output-start requested :allow-filter allow-filter)
         (sb-thread:with-mutex (*wal-lock*)
           (logical-wal-cursor-check-scope cursor)
           (when (and (not (wal-replication-slot-child-owner (wal-retained-slot-scan-slot scan)))
                      (eql progress finished-terminal))
             (setf *wal-logical-slot-read-continuation*
                   (logical-wal-certify-boundary source progress)))
           (wal-logical-reader-return transactions progress exhausted catalog-evidence))))
     :batch-policy :logical-reader)))

(defun wal-logical-slot-read-transactions
    (name &key upto-lsn from-lsn
            (max-transactions +max-logical-read-transactions+)
            (max-bytes +max-logical-read-bytes+)
            (max-scan-bytes +max-logical-read-scan-bytes+))
  "Read committed transactions at a pinned, fixed durable horizon.
Return transactions, processed progress and a third value indicating that the
scan reached its horizon rather than stopping at a configured limit.
MAX-SCAN-BYTES is a soft forward limit at completed batch boundaries, measured
from the requested output position, including batches without rows.  Replay
before that position is separate, interruptible validation within the frozen
horizon. This limit does not bound total WAL decoded."
  (wal-logical-reader-validate-limits max-transactions max-bytes max-scan-bytes)
  (call-with-wal-retained-slot-scan
   name from-lsn upto-lsn
   (lambda (scan &optional requested)
     (if requested
         (wal-logical-slot-read-transactions-from-cursor
          scan requested (and (null from-lsn) (equal (wal-retained-slot-scan-plugin scan) "pgoutput"))
          max-transactions max-bytes max-scan-bytes)
         (multiple-value-bind (transactions progress exhausted)
             (wal-logical-slot-read-transactions-from-scan scan max-transactions max-bytes max-scan-bytes)
           (sb-thread:with-mutex (*wal-lock*)
             (wal-retained-slot-scan-validate-under-lock scan)
             (wal-logical-reader-return transactions progress exhausted)))))
   :replay-from-restart :known))
