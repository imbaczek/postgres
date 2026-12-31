;;;; Native logical transaction delivery, snapshot handoff and COPY lifecycle.

(in-package #:pg)

(defun send-logical-progress (stream lsn)
  "Send LSN only after the logical reader scanned through that safe boundary."
  (send-replication-xlog-data
   stream lsn lsn (pgoutput-build-safe-progress-message lsn)))

(defvar *pgoutput-transactional-ddl-p* nil
  "Whether the held native stream negotiated transactional DDL.")

(defun send-logical-transaction (stream transaction wal-end)
  ;; Validate the entire staged spool before emitting a transaction frame.
  (logical-transaction-map-send-changes
   transaction
   (lambda (change)
     (when (and (eq (logical-change-kind change) :transaction-ddl)
                (not *pgoutput-transactional-ddl-p*))
       (error "native stream has not negotiated transactional DDL"))
     (when (member (logical-change-kind change) '(:insert :update :delete))
       (pgoutput-build-relation change)
       (pgoutput-row-change-size change))))
  (if (zerop (logical-transaction-xid transaction))
      (let ((count 0))
        (logical-transaction-map-send-changes
         transaction
         (lambda (change)
           (incf count)
           (unless (and (= count 1)
                        (member (logical-change-kind change) '(:ddl :sequence-state)))
             (error "catalog logical transaction must contain one standalone event"))
           (send-replication-xlog-data
            stream (logical-transaction-commit-lsn transaction) wal-end
            (pgoutput-build-message change transaction))))
        (unless (= count 1)
          (error "catalog logical transaction must contain one standalone event")))
      (progn
        (send-replication-xlog-data stream (logical-transaction-commit-lsn transaction) wal-end
                                    (pgoutput-build-begin transaction :native))
        (logical-transaction-map-send-changes
         transaction
         (lambda (change)
           (if (member (logical-change-kind change) '(:truncate :transaction-ddl))
               (send-replication-xlog-data
                stream (logical-transaction-commit-lsn transaction) wal-end
                (pgoutput-build-message change transaction))
               (progn
                 (send-replication-xlog-data
                  stream (logical-transaction-commit-lsn transaction) wal-end
                  (pgoutput-build-relation change))
                 (send-logical-row-xlog-data
                  stream (logical-transaction-commit-lsn transaction) wal-end change)))))
        (send-replication-xlog-data stream (logical-transaction-commit-lsn transaction) wal-end
                                    (pgoutput-build-commit transaction :native)))))

(defun logical-scan-budget-limit (override failpoint action)
  "Return the scan budget, permitting a narrow value only for crash tests."
  (if (null override)
      +max-logical-read-scan-bytes+
      (progn
        (unless (and (string-equal (or failpoint "")
                                   "after-scan-progress-before-feedback")
                     (string-equal (or action "") "crash"))
          (error "test scan budget requires the safe-progress crash failpoint"))
        (let ((limit (ignore-errors
                      (parse-integer override :junk-allowed nil))))
          (unless (and limit (<= 1 limit +max-logical-read-scan-bytes+))
            (error "PG_LISP_TEST_LOGICAL_SCAN_BYTES must be between 1 and ~d"
                   +max-logical-read-scan-bytes+))
          limit))))

(defun logical-stream-scan-budget-bytes ()
  (logical-scan-budget-limit
   (sb-ext:posix-getenv "PG_LISP_TEST_LOGICAL_SCAN_BYTES")
   (sb-ext:posix-getenv "PG_LISP_TEST_FAILPOINT")
   (sb-ext:posix-getenv "PG_LISP_TEST_FAILPOINT_ACTION")))

(defun replication-status-position (status)
  (let ((write-lsn (getf status :write))
        (flush-lsn (getf status :flush))
        (apply-lsn (getf status :apply)))
    (unless (and (= write-lsn flush-lsn) (= flush-lsn apply-lsn))
      (ereport "22023"
               "subscriber write, flush, and apply LSNs must match in this worker"))
    flush-lsn))

(defun finalize-initial-replication-copy (slot-name slot-object requested-lsn status)
  (let ((position (replication-status-position status))
        (finalized nil))
    (unless (= position requested-lsn)
      (ereport "22023"
               "initial copy-complete status must equal the consistent LSN"))
    ;; Keep the exported snapshot registered on validation and pre-finalization
    ;; failures. Once the slot terminal is durable, every exit path can retire it.
    (unwind-protect
         (progn
           (logical-test-failpoint
            :before-copy-slot-finalization slot-name position)
           (sb-sys:without-interrupts
             (wal-finalize-replication-slot-copy
              slot-name position *wal-logical-slot-owner*)
             (setf finalized t))
           ;; This process-crash point is now inside the release scope.
           (logical-test-failpoint
            :after-copy-slot-finalization-before-snapshot-release
            slot-name position))
      (when finalized
        ;; The imported source transaction has ended by the time the subscriber
        ;; sends this status, so snapmgr's exported registration can be retired.
        (release-exported-logical-snapshot-for-slot slot-name slot-object)))
    (when finalized
      (logical-test-failpoint
       :after-snapshot-schema-lease-release slot-name position)
      (setf *wal-logical-slot-read-progress* position))
    position))

(defun validate-stream-status (slot-name sent-lsn status)
  (let ((position (replication-status-position status)))
    (sb-thread:with-mutex (*wal-lock*)
      (let ((slot (wal-find-usable-replication-slot-under-lock slot-name)))
        (unless slot (ereport "42704" "replication slot ~s does not exist" slot-name))
        (unless (<= (wal-replication-slot-confirmed-flush-lsn slot) position sent-lsn)
          (ereport "22023" "standby status is outside sent logical replication progress"))))
    (logical-test-failpoint :before-slot-acknowledgment slot-name position)
    (wal-logical-slot-acknowledge slot-name position)
    ;; LogicalConfirmReceivedLocation() makes the persisted consumer horizon
    ;; visible only after the slot file is durable.
    (logical-test-failpoint :after-slot-acknowledgment slot-name position)
    (wal-sender-note-reply *wal-sender* (getf status :write) (getf status :flush)
                           (getf status :apply) (getf status :reply-time 0))
    position))

(defun end-logical-copy-mode (stream)
  (write-message stream #\c (make-payload))
  (send-command-complete stream "START_REPLICATION")
  (send-ready-for-query stream #\I))

(defun stream-logical-replication-loop (stream slot-name initial-lsn &optional state)
  "Read through the shutdown target and wait for confirmed standby feedback.
The caller releases the slot before sending shutdown completion."
  (let ((sent-lsn initial-lsn))
    (loop
      (wal-sender-shutdown-observe)
      (unless
          (call-with-logical-reader-spools
           (lambda ()
             (multiple-value-bind (transactions progress-lsn exhausted)
                 (with-live-operation
                   (wal-logical-slot-read-transactions
                    slot-name :upto-lsn (wal-sender-shutdown-target)
                    :max-transactions 1
                    :max-scan-bytes (logical-stream-scan-budget-bytes)))
               (let ((advanced (or transactions (> progress-lsn sent-lsn))))
                 (cond
                   (transactions
                    (let* ((transaction (first transactions))
                           (commit-lsn (logical-transaction-commit-lsn transaction)))
                      (send-logical-transaction stream transaction progress-lsn)
                      (setf sent-lsn commit-lsn)
                      (wal-sender-note-sent *wal-sender* commit-lsn)))
                   ((> progress-lsn sent-lsn)
                    (send-logical-progress stream progress-lsn)
                    (setf sent-lsn progress-lsn)
                    (wal-sender-note-sent *wal-sender* progress-lsn))
                   (t
                    (when exhausted (wal-sender-set-state *wal-sender* "streaming"))
                    (send-replication-keepalive stream sent-lsn)))
                 (let ((status (logical-stream-read-status stream state)))
                   (when status
                     (let ((position (with-live-operation
                                       (validate-stream-status slot-name sent-lsn status))))
                       (when advanced (setf sent-lsn position)))
                     (when (logical-stream-acknowledge-shutdown state progress-lsn)
                       (return-from stream-logical-replication-loop :shutdown))
                     (unless advanced (sleep 0.05))
                     t))))))
        (return :disconnect)))))

(defun logical-command-option-boolean (command name)
  (let ((option (and command
                     (assoc name (logical-replication-command-options command) :test #'equal))))
    (and option (replication-option-boolean name (cdr option)))))

(defun start-logical-replication (stream slot-name requested-lsn &optional command)
  (when (and command
             (sb-thread:with-mutex (*wal-lock*)
               (let ((slot (wal-find-usable-replication-slot-under-lock slot-name)))
                 (and slot (equal (wal-replication-slot-plugin slot) "pgoutput")))))
    (when (assoc "transactional_ddl" (logical-replication-command-options command) :test #'equal)
      (ereport "42601" "transactional_ddl is a private replication option"))
    (return-from start-logical-replication
      (start-standard-logical-replication stream command)))
  (when (and command
             (assoc "publication_names" (logical-replication-command-options command)
                    :test #'equal))
    (ereport "0A000" "publication options require a pgoutput slot"))
  (call-with-wal-sender-stream
   (lambda ()
     (let ((copy-mode-p nil) (reason nil) (io-state nil))
       (handler-case-nonfatal
        (progn
          (wal-logical-slot-validate-start-position slot-name requested-lsn :validate-wal nil)
          (call-with-logical-replication-slot
           slot-name
           (lambda (slot)
             (let* ((plugin (wal-replication-slot-plugin slot))
                    (transactional (wal-transactional-ddl-slot-plugin-p plugin))
                    (requested (logical-command-option-boolean command "transactional_ddl"))
                    (binary (logical-command-option-boolean command "binary_bytea")))
               (unless (wal-native-slot-plugin-p plugin)
                 (ereport "0A000" "standard pgoutput streaming is not implemented"))
               (unless (eql requested transactional)
                 (if transactional
                     (ereport "0A000" "replication slot requires transactional DDL support")
                     (ereport "0A000" "replication slot does not support transactional DDL")))
               (when (and (eq (wal-slot-profile slot) :binary-bytea) (not binary))
                 (ereport "0A000" "replication slot requires binary bytea transport"))
               (let ((initial-copy-p
                       (null (wal-replication-slot-confirmed-flush-lsn slot))))
                 (wal-logical-slot-validate-start-position
                  slot-name requested-lsn)
                 (wal-sender-note-sent *wal-sender* (wal-replication-slot-restart-lsn slot))
                 (send-copy-both-response stream)
                 (setf copy-mode-p t)
                 (let ((first-status (replication-standby-status stream)))
                   (unless first-status
                     (return-from start-logical-replication nil))
                   (if initial-copy-p
                       (finalize-initial-replication-copy
                        slot-name slot requested-lsn first-status)
                       (let ((position (replication-status-position first-status)))
                         (unless (= position requested-lsn)
                           (ereport "22023"
                                    "first resumed standby status must equal the requested LSN"))
                         (wal-logical-slot-accept-resume-position
                          slot-name requested-lsn)))
                   (wal-sender-note-reply *wal-sender* (getf first-status :write)
                                          (getf first-status :flush) (getf first-status :apply)
                                          (getf first-status :reply-time 0)))
                 (let ((*pgoutput-binary-bytea* binary)
                       (*pgoutput-transactional-ddl-p* transactional))
                   (call-with-logical-stream-io
                    stream slot
                    (lambda (state)
                      (setf io-state state)
                      (wal-sender-stream-logical-ready slot)
                      (setf reason (stream-logical-replication-loop
                                    stream slot-name requested-lsn state))))))))
           :allow-initial-copy t)
          (case reason
            (:shutdown (standard-finish-shutdown io-state))
            (:disconnect (ignore-errors (close stream :abort t)))
            (otherwise (when copy-mode-p (end-logical-copy-mode stream)))))
        (condition
         (if (typep condition 'logical-stream-disconnect)
             (ignore-errors (close stream :abort t))
             (if copy-mode-p
                 (progn
                   (send-error-response stream condition)
                   (end-logical-copy-mode stream))
                 (progn
                   (send-error-response stream condition)
                   (send-ready-for-query stream #\I))))))))))
