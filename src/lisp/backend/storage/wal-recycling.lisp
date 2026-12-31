;;;; Checkpoint publication, segment recycling and CLOG resets.

(in-package #:pg)

(declaim (ftype function startup-checkpoint-commit-ts-facts))

(declaim (ftype function wal-settle-page-publications-under-lock))

(defun wal-checkpoint-core ()
  "Write all cached pages, sync durable state, and advance the redo pointer.
Capture installed commit timestamp facts before taking storage locks. Under the
WAL lock, freeze resource facts before planning placement and rotation. Check the
encoded size against that plan before appending the checkpoint. Include known
full page writes policy, including OFF, and advance its checkpoint witness only
after checkpoint control publication. Include known logical status and advance
its witness at the same boundary. Extra full page images remain native format
when the policy is OFF.
Settle pending pages, then require page and CLOG debt to be empty before appending
any checkpoint batch records. Shutdown can defer recycling until its senders
release their claims to the retained WAL."
  (let ((commit-ts-facts (startup-checkpoint-commit-ts-facts)))
    ;; CHECKPOINT follows the global write-lock -> WAL-lock order.
    (with-write-lock
      (with-wal-critical
        (wal-settle-page-publications-under-lock)
        (wal-require-no-pending-storage)
        (wal-process-pending-logical-disable-under-lock #'values)
        (let ((keys (wal-primary-page-keys))
              (fpw-facts (wal-current-full-page-writes-fields))
              (logical-facts (wal-current-logical-decoding-fields)))
          (wal-primary-preflight-page-keys keys)
          (with-wal-primary-page-spool (spool)
            (wal-primary-record-page-xids keys (wal-append-batch-start))
            (wal-primary-append-pages keys spool)
            (wal-primary-seal-page-spool spool)
            (let* ((checkpoint-facts
                     (append (wal-copy-control-resource-fields *wal-control-metadata*)
                             commit-ts-facts (wal-outcome-time-fields *wal-outcome-max-time*)
                             fpw-facts logical-facts))
                   (size (wal-checkpoint-record-size checkpoint-facts))
                   (start (wal-next-record-start size))
                   (snapshot (wal-capture-checkpoint-snapshot start checkpoint-facts))
                   (payload (wal-encode-checkpoint-snapshot snapshot))
                   (checkpoint-end
                     (progn
                       (unless (= size (+ +wal-header-size+ (length payload)))
                         (error "checkpoint encoding differs from planned size"))
                       (wal-append-record +wal-record-checkpoint+ 0 payload))))
              (wal-flush)
              (wal-test-pause :after-checkpoint-wal-flush)
              (wal-primary-apply-page-spool spool)
              (wal-clear-page-cache)
              (smgr-fsync-all)
              (clog-fsync)
              (fsync-directory *pgdata*)
              (fsync-directory (merge-pathnames "base/" *pgdata*))
              (fsync-directory (merge-pathnames "global/" *pgdata*))
              (wal-save-checkpoint-control checkpoint-end snapshot (clog-file-extent))
              (wal-fpw-note-published-checkpoint snapshot)
              (wal-logical-note-published-checkpoint snapshot)
              (wal-test-pause :after-checkpoint-control)
              (wal-remove-checkpointed-segments-under-wal-lock checkpoint-end)))))))
  (values))

(declaim (ftype function wal-prepare-slot-recycling-under-lock))

(defun wal-checkpoint-recycling-segment (checkpoint-lsn)
  "Return the segment containing the checkpoint's last byte; zero for LSN zero."
  (if (zerop checkpoint-lsn) 0 (floor (1- checkpoint-lsn) +wal-segment-size+)))

(declaim (ftype function startup-primary-wal-archive-enabled-p query-temp-lstat))

(declaim (ftype function query-temp-open-directory query-temp-fd-child-path))

(declaim (ftype function wal-archive-try-reconcile-ready-under-lock wal-archive-recycle-segment))

(defun wal-remove-checkpointed-segments-under-wal-lock (checkpoint-lsn &optional (current *wal-durable-lsn*))
  "Plan and remove a contiguous WAL prefix under WAL exclusion.
Active standard-policy owners defer removal in a process-local ticket; the caller
retries outside locks after stopping them. Independent XID and snapshot floors
also constrain removal. CURRENT freezes the endpoint across that retry, while
each calculation captures the current retention settings."
  ;; Publish ready markers before other recycling fences.
  (when (startup-primary-wal-archive-enabled-p)
    (wal-archive-try-reconcile-ready-under-lock))
  (when (logical-slot-continuation-gc-fenced-p *pgdata*)
    (return-from wal-remove-checkpointed-segments-under-wal-lock (values)))
  (when *wal-shutdown-defer-recycling*
    (return-from wal-remove-checkpointed-segments-under-wal-lock (values)))
  (wal-settle-page-publications-under-lock)
  (wal-require-no-pending-page-publication)
  (let ((checkpoint-segment (wal-checkpoint-recycling-segment checkpoint-lsn)))
    (multiple-value-bind (keep-segment requests)
        (wal-prepare-slot-recycling-under-lock checkpoint-segment current)
      (when requests
        (setf *wal-slot-recycling-pending*
              (wal-capture-slot-recycling-work checkpoint-lsn current requests))
        (return-from wal-remove-checkpointed-segments-under-wal-lock
          (values nil requests)))
      (logical-test-failpoint :before-slot-wal-removal keep-segment)
      (setf *wal-slot-recycling-pending* nil)
      (let ((removed nil)
            (archiving (startup-primary-wal-archive-enabled-p)))
        (dolist (segment (wal-discover-segments))
          (when (< segment keep-segment)
            (if archiving
                (unless (wal-archive-recycle-segment segment) (return))
                (progn
                  (when (and *wal-output-stream* (eql segment *wal-output-segment*))
                    (close *wal-output-stream*)
                    (setf *wal-output-stream* nil *wal-output-segment* nil))
                  (handler-case
                      (progn
                        (delete-file (wal-segment-path segment))
                        (setf removed t))
                    (file-error () (return)))))))
        (when removed (fsync-directory (wal-directory))))))
  (values))

(defun wal-log-clog-reset-under-lock ()
  "Append and flush the reset record with staged pages under WAL lock.
The caller keeps WAL locked through subsequent CLOG file replacement; this
function does not replace the file itself."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (wal-require-no-pending-storage)
  (let* ((next-xid (symbol-value '*next-xid*))
         (keys (wal-primary-page-keys))
         (payload (make-array 8 :element-type '(unsigned-byte 8) :initial-element 0)))
    (wal-primary-preflight-page-keys keys)
    (with-wal-primary-page-spool (spool)
      (wal-primary-record-page-xids keys (wal-append-batch-start))
      (wal-primary-append-pages keys spool)
      (wal-primary-seal-page-spool spool)
      (wal-set-u64 payload 0 next-xid)
      (wal-append-record +wal-record-clog-reset+ next-xid payload)
      (wal-flush)
      (wal-primary-apply-page-spool spool)
      (wal-clear-page-cache)))
  (values))

(defun wal-log-clog-reset ()
  "Log a CLOG reset under WAL exclusion after checking pending debt."
  (when *wal-ready*
    (with-wal-critical
      (wal-settle-page-publications-under-lock)
      (wal-require-no-pending-storage)
      (wal-log-clog-reset-under-lock)))
  (values))
