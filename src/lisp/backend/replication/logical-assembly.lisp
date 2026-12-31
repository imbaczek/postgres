;;;; Spilled event reconstruction and ordered WAL fragment validation.

(in-package #:pg)

(defstruct (logical-recovery-assembler
            (:constructor make-logical-recovery-assembler (limit)))
  limit (bytes 0) total (received 0) buffer spool (crc #xffffffff))

(defun logical-close-recovery-assembler (assembler)
  "Release an incomplete replay or logical-slot event and its file owner."
  (when (logical-recovery-assembler-spool assembler)
    (close-logical-spool (logical-recovery-assembler-spool assembler))
    (setf (logical-recovery-assembler-spool assembler) nil))
  (setf (logical-recovery-assembler-buffer assembler) nil
        (logical-recovery-assembler-total assembler) nil
        (logical-recovery-assembler-received assembler) 0
        (logical-recovery-assembler-crc assembler) #xffffffff)
  (values))

(defun logical-recovery-assembler-append (assembler total offset bytes &key materialize on-complete)
  "Assemble an event, spilling when large; decode it if MATERIALIZE is true."
  (let ((size (length bytes)))
    (unless (and (typep bytes '(vector (unsigned-byte 8)))
                 (integerp total) (plusp total) (integerp offset) (not (minusp offset))
                 (plusp size) (<= (+ offset size) total))
      (error "invalid logical WAL fragment bounds"))
    (if (logical-recovery-assembler-total assembler)
        (unless (and (= total (logical-recovery-assembler-total assembler))
                     (= offset (logical-recovery-assembler-received assembler)))
          (error "logical WAL fragments are out of order"))
        (progn
          (unless (zerop offset) (error "logical WAL event does not start at offset zero"))
          (when (> total
                   (logical-recovery-assembler-limit assembler))
            (error "logical WAL event exceeds its change limit"))
          (setf (logical-recovery-assembler-total assembler) total)
          (incf (logical-recovery-assembler-bytes assembler) total)
          (if (<= total *logical-capture-memory-bytes*)
              (setf (logical-recovery-assembler-buffer assembler)
                    (make-array total :element-type '(unsigned-byte 8)))
              ;; Replay and slot reads must not inherit a SQL query's temp quota.
              (sb-sys:without-interrupts
                (let ((*query-temp-file-limit-bytes* nil))
                  (setf (logical-recovery-assembler-spool assembler) (make-logical-spool)))))))
    (if (logical-recovery-assembler-spool assembler)
        (let ((spool (logical-recovery-assembler-spool assembler)))
          (call-with-logical-spool-owner
           spool (lambda ()
                   (logical-spool-ensure-file spool)
                   (query-temp-account-space (logical-spool-path spool) size)
                   (write-sequence bytes (logical-spool-stream spool)))))
        (replace (logical-recovery-assembler-buffer assembler) bytes :start1 offset))
    (loop for byte across bytes
          do (setf (logical-recovery-assembler-crc assembler)
                   (logxor (ash (logical-recovery-assembler-crc assembler) -8)
                           (aref *wal-crc32-table*
                                 (logand (logxor (logical-recovery-assembler-crc assembler) byte) #xff)))))
    (incf (logical-recovery-assembler-received assembler) size)
    (when (= (logical-recovery-assembler-received assembler) total)
      (return-from logical-recovery-assembler-append
        (unwind-protect
             (let ((cursor
                     (if (logical-recovery-assembler-spool assembler)
                         (let* ((spool (logical-recovery-assembler-spool assembler))
                                (stream (logical-spool-stream spool)))
                           (finish-output stream)
                           (unless (file-position stream 0) (error "cannot seek logical event spool"))
                           (make-logical-cursor :stream stream :size total))
                         (make-logical-cursor :bytes (logical-recovery-assembler-buffer assembler)))))
               (cond (on-complete
                      (funcall on-complete cursor (logxor (logical-recovery-assembler-crc assembler) #xffffffff)))
                     (materialize
                      (let ((*logical-validation-only* nil))
                        (logical-decode-change-from-cursor cursor)))
                     (t (logical-validate-change-from-cursor cursor))))
          (logical-close-recovery-assembler assembler)))))
  (values))

(defun logical-recovery-assembler-finish (assembler)
  (when (logical-recovery-assembler-total assembler)
    (error "logical WAL transaction ends within an event"))
  (values))

(defstruct (logical-fragment-batch
            (:constructor make-logical-fragment-batch (limit)))
  limit xid count (next 0) assembler validate-only schema-state)

(defun logical-fragment-batch-accept (batch xid payload &key validate-only on-complete)
  "Validate an ordered fragment; decode completed events unless VALIDATE-ONLY."
  (when (eq (logical-fragment-batch-schema-state batch) :schema-contract)
    (error "logical events follow the transaction schema contract"))
  (multiple-value-bind (index count total offset bytes) (logical-decode-fragment payload)
    (unless (and (integerp xid) (plusp xid))
      (error "logical row-change record has no transaction ID"))
    (if (logical-fragment-batch-count batch)
        (unless (and (= xid (logical-fragment-batch-xid batch))
                     (= count (logical-fragment-batch-count batch))
                     (= index (logical-fragment-batch-next batch))
                     (eq (not (null validate-only)) (logical-fragment-batch-validate-only batch)))
          (error "logical WAL fragments are out of order or change transaction"))
        (unless (zerop index)
          (error "logical WAL fragments do not start at index zero")))
    (let ((assembler (or (logical-fragment-batch-assembler batch)
                         (make-logical-recovery-assembler (logical-fragment-batch-limit batch)))))
      ;; Publish the assembler before it can acquire a recovery spool.
      (setf (logical-fragment-batch-assembler batch) assembler
            (logical-fragment-batch-validate-only batch) (not (null validate-only)))
      (multiple-value-bind (change schema-contract-p)
          (logical-recovery-assembler-append assembler total offset bytes
                                             :materialize (not validate-only) :on-complete on-complete)
        (case (if (logical-change-p change)
                  (classify-logical-transaction-change change schema-contract-p)
                  change)
          (:transaction-ddl (setf (logical-fragment-batch-schema-state batch) :transaction-ddl))
          (:schema-contract
           (unless (eq (logical-fragment-batch-schema-state batch) :transaction-ddl)
             (error "logical schema contract has no preceding transactional DDL"))
           (setf (logical-fragment-batch-schema-state batch) :schema-contract)))
        (setf (logical-fragment-batch-xid batch) xid
              (logical-fragment-batch-count batch) count
              (logical-fragment-batch-next batch) (1+ index))
        (when (logical-change-p change) change)))))

(defun logical-fragment-batch-finish (batch xid &optional catalog-transaction-p)
  "Validate that XID commits the complete fragment sequence at an event boundary."
  (when (logical-fragment-batch-schema-state batch)
    (unless catalog-transaction-p
      (error "transactional logical DDL requires a catalog transaction terminal"))
    (unless (eq (logical-fragment-batch-schema-state batch) :schema-contract)
      (error "transactional logical DDL has no schema contract")))
  (unless (and (logical-fragment-batch-count batch)
               (= xid (logical-fragment-batch-xid batch))
               (= (logical-fragment-batch-next batch) (logical-fragment-batch-count batch)))
    (error "logical WAL fragments do not match their commit record"))
  (logical-recovery-assembler-finish (logical-fragment-batch-assembler batch))
  (values))
