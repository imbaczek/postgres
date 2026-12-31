;;;; standard.lisp -- native nonstreamed pgoutput sender.
(in-package #:pg)

(defun standard-send-scoped-transaction (state transaction names)
  "Preflight selection, then send without retaining the selected changes."
  (let ((selected nil))
    (standard-map-selected-send-changes
     transaction names
     (lambda (change)
       (setf selected t)
       (if (and (consp change) (eq (car change) :truncate))
           (progn
             (dolist (relation (cdr change)) (pgoutput-build-relation relation))
             (pgoutput-build-truncate (mapcar #'logical-change-relation-oid (cdr change))))
           (progn (pgoutput-build-relation change) (pgoutput-row-change-size change)))))
    (unless selected (return-from standard-send-scoped-transaction t))
    (unless (standard-xlog-data state (pgoutput-build-begin transaction :standard))
      (return-from standard-send-scoped-transaction nil))
    (standard-map-selected-send-changes
     transaction names
     (lambda (change)
       (when (standard-stream-stop-reason state)
         (return-from standard-send-scoped-transaction nil))
       (if (and (consp change) (eq (car change) :truncate))
           (progn
             (dolist (relation (cdr change))
               (unless (standard-xlog-data state (pgoutput-build-relation relation))
                 (return-from standard-send-scoped-transaction nil)))
             (unless (standard-xlog-data
                      state (pgoutput-build-truncate
                             (mapcar #'logical-change-relation-oid (cdr change))))
               (return-from standard-send-scoped-transaction nil)))
           (progn
             (unless (standard-xlog-data state (pgoutput-build-relation change))
               (return-from standard-send-scoped-transaction nil))
             (unless (standard-xlog-row state change)
               (return-from standard-send-scoped-transaction nil))))
       (standard-maybe-keepalive state)))
    (logical-test-failpoint :before-standard-commit (standard-stream-slot-name state)
                            (logical-transaction-commit-lsn transaction) transaction)
    (unless (standard-xlog-data state (pgoutput-build-commit transaction :standard)
                                (logical-transaction-commit-lsn transaction))
      (return-from standard-send-scoped-transaction nil))
    (not (standard-stream-stop-reason state))))

(defun standard-transaction-visible-p (transaction floor)
  "Replay a transaction until its complete commit end is acknowledged.
C decode.c compares the commit record start, and normal C apply feedback reports
the end. We also accept interior flush positions, so conservatively replay when
that position cannot certify the whole transaction; retention alone is not enough."
  (> (logical-transaction-commit-lsn transaction) floor))

(defun standard-stream-loop (state)
  "Stream logical transactions and process real standby feedback.
Catchup changes to streaming when the captured scan horizon is exhausted.
A client CopyDone receives CopyDone here. Server shutdown completes separately
after the slot is released, with a single COPY 0 command completion."
  (block streaming
    (loop
      (standard-poll-feedback state)
      (when (standard-stream-stop-reason state) (return))
      (let ((advanced nil) (exhausted nil))
        (when (< (standard-stream-pending-count state) +standard-stream-boundary-limit+)
          (call-with-logical-reader-spools
           (lambda ()
             (multiple-value-bind (transactions progress exhausted-p catalog-evidence)
                 (with-live-operation
                   (wal-logical-slot-read-transactions
                    (standard-stream-slot-name state)
                    :upto-lsn (wal-sender-shutdown-target)
                    :from-lsn (standard-stream-scan-cursor state) :max-transactions 1))
               (setf exhausted exhausted-p)
               (dolist (transaction transactions)
                 (when (standard-transaction-visible-p transaction (standard-stream-emit-floor state))
                   (unless (standard-send-scoped-transaction
                            state transaction (standard-stream-publication-names state))
                     (return-from streaming nil))))
               (when (> progress (standard-stream-scan-cursor state))
                 (setf advanced t (standard-stream-scan-cursor state) progress)
                 (standard-note-frontier state progress catalog-evidence)
                 (with-live-operation (standard-acknowledge-flush state)))))))
        (standard-maybe-keepalive state)
        (when (and (not (standard-stream-stop-reason state))
                   (wal-sender-acknowledge-logical-shutdown
                    (standard-stream-slot-object state) (standard-stream-scan-cursor state)
                    :partial (standard-stream-raw-partial-p state)))
          (setf (standard-stream-stop-reason state) :shutdown)
          (return))
        (unless advanced
          (when exhausted (wal-sender-set-state *wal-sender* "streaming"))
          (sb-sys:wait-until-fd-usable
           (sb-bsd-sockets:socket-file-descriptor (standard-stream-socket state)) :input 0.05 nil)))))
  (when (eq (standard-stream-stop-reason state) :done)
    (standard-write-frame state #\c #() :finish-copy t))
  (standard-stream-stop-reason state))

(defun start-standard-logical-replication (stream command)
  "Start a logical stream with status scoped to this command. Seed sent status at
the slot restart position, then advance it only from processed or sent frontiers;
the envelope's WAL end alone is not a sent frontier."
  (call-with-wal-sender-stream
   (lambda ()
     (let* ((state nil)
            (reason
              (handler-case
                  (call-with-logical-replication-slot
                   (logical-replication-command-slot-name command)
                   (lambda (slot)
                     (unless (equal (wal-replication-slot-plugin slot) "pgoutput")
                       (ereport "0A000" "standard replication requires a pgoutput slot"))
                     (let* ((names (standard-publication-names command))
                            (confirmed (wal-replication-slot-confirmed-flush-lsn slot)))
                       (setf state (make-standard-stream
                                    :stream stream :socket (backend-socket *backend*)
                                    :slot-name (wal-replication-slot-name slot) :slot-object slot
                                    :publication-names names
                                    :emit-floor
                                    (max confirmed (logical-replication-command-requested-lsn command))
                                    :scan-cursor (wal-replication-slot-restart-lsn slot)
                                    :safe-frontier confirmed :reported-flush confirmed
                                    :restart-floor (wal-replication-slot-restart-lsn slot)))
                       (logical-test-failpoint
                        :standard-stream-start (wal-replication-slot-name slot)
                        (logical-replication-command-protocol-version command) names)
                       (wal-sender-note-sent *wal-sender* (wal-replication-slot-restart-lsn slot))
                       (send-copy-both-response stream)
                       ;; Preserve input read-ahead while switching the fully drained
                       ;; output side of SBCL's dual-channel stream to raw sends.
                       (finish-output stream)
                       (wal-sender-stream-logical-ready slot)
                       (let* ((option (assoc "binary" (logical-replication-command-options command) :test #'equal))
                              (*pgoutput-binary-bytea* (and option (replication-option-boolean "binary" (cdr option)))))
                         (standard-stream-loop state)))))
                (standard-replication-timeout ()
                  (ignore-errors (close stream :abort t))
                  :disconnect))))
       ;; C releases its slot before both completion results and the following query.
       (case reason
         (:done
          (send-command-complete stream "COPY 0")
          (send-command-complete stream "START_REPLICATION")
          (send-ready-for-query stream #\I))
         (:shutdown (standard-finish-shutdown state))
         (:disconnect (ignore-errors (close stream :abort t))))))))
