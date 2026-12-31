;;;; Logical reader batch boundaries, catalog evidence and limits.

(in-package #:pg)

(defvar *wal-logical-slot-read-progress* nil)

(defvar *wal-logical-slot-read-continuation* nil)

(defun wal-logical-reader-reset-batch (state batch-open-p)
  (let ((batch (logical-reader-state-fragment-batch state)))
    (when (and batch (logical-fragment-batch-assembler batch))
      (logical-close-recovery-assembler (logical-fragment-batch-assembler batch))))
  (when (logical-reader-state-spool state)
    (close-logical-spool (logical-reader-state-spool state)))
  (setf (logical-reader-state-spool state) nil
        (logical-reader-state-catalog-p state) nil
        (logical-reader-state-catalog-prefix state) nil
        (logical-reader-state-row-p state) nil
        (logical-reader-state-batch-open-p state) batch-open-p
        (logical-reader-state-fragment-batch state) nil
        (logical-reader-state-xid state) nil
        (logical-reader-state-chunk-count state) nil
        (logical-reader-state-next-chunk state) 0
        (logical-reader-state-change-bytes state) 0
        (logical-reader-state-changes state) '())
  (values))

(defun wal-logical-reader-start-batch (state)
  ;; Recovery treats an unterminated group as a crash tail and starts staging
  ;; anew at the next batch marker. Match that rule so later commits remain
  ;; readable after an interrupted earlier commit.
  (wal-logical-reader-reset-batch state t))

(defun wal-logical-reader-add-chunk (state record)
  (unless (logical-reader-state-batch-open-p state)
    (error "logical WAL changes appear outside a batch"))
  (when (or (logical-reader-state-catalog-p state)
            (logical-reader-state-catalog-prefix state))
    (error "row changes follow a logical catalog event in the same WAL batch"))
  (if (logical-fragment-payload-p (wal-record-payload record))
      (progn
        (when (and (logical-reader-state-chunk-count state)
                   (null (logical-reader-state-fragment-batch state)))
          (error "logical WAL batch mixes fragment and legacy records"))
        (let* ((batch (or (logical-reader-state-fragment-batch state)
                          (make-logical-fragment-batch +max-logical-wal-event-bytes+)))
               (change (progn
                         ;; Publish ownership before acceptance can acquire a file.
                         (setf (logical-reader-state-fragment-batch state) batch)
                         (logical-fragment-batch-accept batch (wal-record-xid record)
                                                        (wal-record-payload record)
                                                        :on-complete
                                                        (when *logical-reader-spool-scope*
                                                          (lambda (cursor crc)
                                                            (logical-reader-store-fragment-cursor state cursor crc)))))))
          (setf (logical-reader-state-fragment-batch state) batch
                (logical-reader-state-xid state) (logical-fragment-batch-xid batch)
                (logical-reader-state-chunk-count state) (logical-fragment-batch-count batch)
                (logical-reader-state-next-chunk state) (logical-fragment-batch-next batch)
                (logical-reader-state-change-bytes state)
                (logical-recovery-assembler-bytes (logical-fragment-batch-assembler batch)))
          (when change
            (setf (logical-reader-state-row-p state) t)
            (logical-reader-store-change state change))))
      (progn
        (when (logical-reader-state-fragment-batch state)
          (error "logical WAL batch mixes fragment and legacy records"))
        (multiple-value-bind (xid count next-index change-bytes changes events)
            (let ((*logical-validation-only* nil))
              (wal-advance-logical-change-chunk
               record (logical-reader-state-xid state) (logical-reader-state-chunk-count state)
               (logical-reader-state-next-chunk state) (logical-reader-state-change-bytes state)
               (not (null *logical-reader-spool-scope*))))
          (setf (logical-reader-state-xid state) xid
                (logical-reader-state-chunk-count state) count
                (logical-reader-state-next-chunk state) next-index
                (logical-reader-state-change-bytes state) change-bytes)
          (loop for change in changes
                for event in (if events events (make-list (length changes))) do
                  (setf (logical-reader-state-row-p state) t)
                  (if events (logical-reader-store-validated-event state change event)
                      (logical-reader-store-change state change))))))
  (values))

(defun wal-logical-reader-add-catalog-event (state record)
  (unless (logical-reader-state-batch-open-p state)
    (error "logical catalog event appears outside a WAL batch"))
  (when (or (logical-reader-state-chunk-count state)
            (logical-reader-state-catalog-p state)
            (logical-reader-state-row-p state))
    (error "logical catalog event is mixed with other changes in a WAL batch"))
  (unless (zerop (wal-record-xid record))
    (error "logical catalog event must not carry a transaction ID"))
  (let* ((bytes (wal-record-payload record))
         (change (logical-decode-catalog-event bytes)))
    (setf (logical-reader-state-catalog-p state) t)
    (when (= (logical-change-database-oid change)
             (logical-reader-state-database-oid state))
      (let ((next-bytes (+ (logical-reader-state-change-bytes state)
                           (length bytes))))
        (when (> next-bytes +max-logical-wal-transaction-bytes+)
          (error "logical catalog event exceeds the 65 MiB transaction limit"))
        (setf (logical-reader-state-change-bytes state) next-bytes)
        (logical-reader-store-change state change))))
  (values))

(defun wal-logical-reader-note-catalog-chunk (state record)
  (unless (and (logical-reader-state-batch-open-p state)
               (not (logical-reader-state-catalog-p state)))
    (error "WAL catalog chunk is outside the catalog batch prefix"))
  (setf (logical-reader-state-catalog-prefix state)
        (wal-note-catalog-chunk-prefix record (logical-reader-state-catalog-prefix state)))
  (values))

(defun wal-logical-reader-finish-batch (state record &optional (emit t))
  "Validate and finish a batch; retain its transaction only when EMIT is true."
  (unless (logical-reader-state-batch-open-p state)
    (error "logical WAL terminal appears outside a batch"))
  (wal-check-catalog-chunk-prefix record (logical-reader-state-catalog-prefix state))
  (let* ((record-type (wal-record-type record))
         (catalog-terminal-p
           (member record-type (list +wal-record-catalog+
                                     +wal-record-catalog-commit+)))
         (changes
           (remove-if-not
            (lambda (change)
              (= (logical-change-database-oid change)
                 (logical-reader-state-database-oid state)))
            (logical-reader-state-changes state)))
         (metadata (when (wal-empty-metadata-terminal-type-p record-type)
                     (wal-validate-empty-metadata-terminal record *wal-recovery-reservation-batch-clean-p*)))
         (commit-timestamp nil)
         (spool (logical-reader-state-spool state))
         (has-changes (or changes spool))
         (catalog-event-p (or (logical-reader-state-catalog-p state)
                              (some (lambda (change) (member (logical-change-kind change)
                                                             '(:ddl :sequence-state))) changes)))
         (row-change-p (or (logical-reader-state-row-p state)
                           (some (lambda (change) (member (logical-change-kind change)
                                                          '(:insert :update :delete :truncate))) changes))))
    (cond
      ((wal-transaction-terminal-type-p record-type)
       ;; Even a batch without local changes advances the reader's progress.
       (setf commit-timestamp (wal-record-commit-timestamp record))
       (when (logical-reader-state-fragment-batch state)
         (logical-fragment-batch-finish (logical-reader-state-fragment-batch state)
                                        (wal-record-xid record)
                                        (= record-type +wal-record-catalog-transaction-commit+)))
       (when catalog-event-p
         (error "logical catalog events are attached to a row commit"))
       (when (logical-reader-state-chunk-count state)
         (unless (and (= (wal-record-xid record)
                         (logical-reader-state-xid state))
                      (= (logical-reader-state-next-chunk state)
                         (logical-reader-state-chunk-count state)))
           (error "logical WAL chunks do not match their commit record")))
       (when (and emit has-changes)
         (when spool (logical-spool-seal spool))
         (push (make-logical-transaction :spool spool :xid (wal-record-xid record)
                                         :commit-timestamp commit-timestamp
                                         :commit-record-lsn (wal-record-start record)
                                         :commit-lsn (wal-record-end record)
                                         :changes changes)
               (logical-reader-state-transactions state))
         (setf (logical-reader-state-spool state) nil)))
      (catalog-terminal-p
       ;; Logical catalog messages retain the protocol's reserved XID zero.
       (setf commit-timestamp (nth-value 2 (wal-record-outcome record)))
       (when (or (logical-reader-state-chunk-count state) row-change-p)
         (error "logical row changes are attached to a catalog WAL batch"))
       (when (and emit has-changes)
         (when spool (logical-spool-seal spool))
         (push (make-logical-transaction :spool spool :xid 0
                                         :commit-timestamp commit-timestamp
                                         :commit-record-lsn (wal-record-start record)
                                         :commit-lsn (wal-record-end record)
                                         :changes changes)
               (logical-reader-state-transactions state))
         (setf (logical-reader-state-spool state) nil)))
      ((or (logical-reader-state-chunk-count state)
           (logical-reader-state-catalog-p state)
           (logical-reader-state-row-p state))
       (error "logical changes are attached to an unsupported WAL terminal")))
    (wal-logical-reader-reset-batch state nil)
    (when (= record-type +wal-record-running-xacts+)
      (running-xacts-catalog-xmin metadata))))

(defun wal-logical-reader-has-database-changes-p (state)
  (or (logical-reader-state-spool state)
      (some (lambda (change)
              (= (logical-change-database-oid change)
                 (logical-reader-state-database-oid state)))
            (logical-reader-state-changes state))))

(defun wal-logical-reader-validate-limits
    (max-transactions max-bytes max-scan-bytes)
  (unless (and (integerp max-transactions) (plusp max-transactions))
    (ereport "22023" "logical read transaction limit must be positive"))
  (unless (and (integerp max-bytes) (plusp max-bytes))
    (ereport "22023" "logical read byte limit must be positive"))
  (unless (and (integerp max-scan-bytes) (plusp max-scan-bytes))
    (ereport "22023" "logical WAL scan byte limit must be positive"))
  (values))

(defun wal-logical-reader-return (transactions progress-lsn exhausted-p &optional catalog-evidence)
  "Return transactions, the processed frontier and whether the scan reached its
captured horizon. An early limit returns false for exhaustion."
  (when (and *wal-logical-slot-owner*
             (integerp progress-lsn))
    (setf *wal-logical-slot-read-progress*
          (max (or *wal-logical-slot-read-progress* progress-lsn)
               progress-lsn)))
  (values transactions progress-lsn exhausted-p catalog-evidence))
