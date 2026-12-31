;;;; Initialize WAL and recover the shared storage namespace.

(in-package #:pg)

(defun wal-replace-storage-incarnation-under-lock (&optional begin-publication)
  "Rotate local WAL store identity only after pending page and CLOG debt is gone.
This identity is separate from the source used for remote acknowledgments."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (require-primary-wal-writer-retired-under-lock)
  (wal-require-no-pending-storage)
  (wal-require-no-temp-cleanup-under-lock)
  (wal-revoke-clean-token-under-lock)
  (when begin-publication (funcall begin-publication))
  (smgr-settle-deferred-pages)
  (let ((incarnation (gensym "WAL-STORE-")))
    (wal-logical-info-publish-under-lock nil :rebase t :incarnation incarnation)
    (setf *wal-fpw-state* nil)
    (wal-reset-logical-policy-under-lock)
    incarnation))

(defun wal-replace-storage-incarnation ()
  "Check debt and rotate identity under WAL lock.
The caller must already exclude writers for the whole storage adoption; this
short check alone cannot do so."
  (with-wal-publication-fence (begin-publication)
    (wal-replace-storage-incarnation-under-lock #'begin-publication)))

(declaim (ftype function physical-promotion-check-child-control))

(defun wal-require-supported-timelines (insertion checkpoint)
  "Accept children only through verified child checkpoint control before mutation.

A retained primary reference also requires validation against child history and
its archive before mutation."

  (unless (and (eql insertion 1) (eql checkpoint 1)
               (null (getf (nth-value 6 (wal-read-control-fields)) :retained-reference)))
    (handler-case (physical-promotion-check-child-control insertion checkpoint)
      (error (condition)
        (error "native timeline-keyed WAL is not yet supported without a verified child checkpoint: ~a"
               condition)))))

(defun wal-check-serving-namespace-before-pid ()
  "Refuse legacy primary WAL under the startup flock before publishing PID state."
  (wal-require-qualified-segment-names)
  (wal-read-control-fields))

(defun wal-sync-segments (segments)
  (dolist (segment segments)
    (with-open-file (stream (wal-segment-path segment)
                            :direction :io
                            :element-type '(unsigned-byte 8)
                            :if-exists :append)
      (fsync-stream stream)))
  (values))

(declaim (ftype function wal-scan))

(defun wal-init ()
  "Initialize WAL under startup or equivalent quiescence.
Reject surviving page and CLOG debt and a nonempty cleanup domain before
replacement. Establish a fresh local identity; cleanup owners are released only
after cleanup is confirmed. Policy evidence is unavailable pending recovery when
the checkpoint or scanned WAL contains a policy witness."
  (require-primary-wal-writer-retired)
  (wal-require-no-pending-storage)
  (sb-thread:with-mutex (*wal-lock*)
    (when (and *wal-dirty-store*
               (zerop (wal-dirty-store-resident *wal-dirty-store*))
               (zerop (wal-dirty-store-disk-refs *wal-dirty-store*)))
      (wal-dirty-close-empty-store))
    (wal-require-no-temp-cleanup-under-lock))
  ;; Control identities must be accepted before even syncing directories: a child
  ;; control cannot cause legacy segment scanning, truncation, or tail adoption.
  (multiple-value-bind (checkpoint-lsn durable-lsn snapshot insertion checkpoint-timeline namespace metadata)
      (wal-read-control-fields)
    (when checkpoint-lsn (wal-require-supported-timelines insertion checkpoint-timeline))
    (wal-require-qualified-segment-names)
    (wal-replace-storage-incarnation)
    (setf *wal-control-metadata* metadata
          *wal-segment-namespace* (or namespace :timeline)
          *wal-insert-timeline* (or insertion 1)
          *wal-checkpoint-timeline* (or checkpoint-timeline 1)
          *wal-prev-timeline* (getf snapshot :prev-timeline (or insertion 1)))
    (wal-ensure-directory-durable *pgdata*)
    (wal-ensure-directory-durable (merge-pathnames "global/" *pgdata*))
    (wal-ensure-directory-durable (merge-pathnames "base/" *pgdata*))
    (wal-ensure-directory-durable (merge-pathnames "pg_wal/" *pgdata*))
    (wal-ensure-directory-durable (wal-replication-slot-directory) nil #o700)
    ;; Persist segment entries left visible before an earlier directory sync.
    (fsync-directory (wal-directory))
    (progn
      (when (and (null checkpoint-lsn) (wal-segment-entry-names))
        (error "WAL control file is missing while WAL segments exist"))
      (when *wal-dirty-store*
        (wal-clear-page-cache)
        (wal-dirty-close-empty-store)
        (when *wal-dirty-store* (error "dirty page references remain at WAL initialization")))
      (setf *wal-insert-timeline* (or insertion 1)
            *wal-checkpoint-timeline* (or checkpoint-timeline 1)
            *wal-xid-reserved-through* (getf snapshot :xid-reserved-through)
            *wal-checkpoint-snapshot* snapshot
            *wal-outcome-max-time* (if (plusp (or checkpoint-lsn 0))
                                       (getf snapshot :outcome-max-time)
                                       +wal-empty-outcome-time+)
            *wal-checkpoint-lsn* (or checkpoint-lsn 0)
            *wal-durable-lsn* (or durable-lsn 0)
            *wal-end-lsn* 0
            *wal-ready* t
            *wal-poisoned* nil
            *wal-page-cache-extents* nil
            *wal-page-cache* (make-hash-table :test #'equal)
            *wal-page-cache-xids* (make-hash-table :test #'equal)
            *wal-xid-first-lsn* (make-hash-table :test #'eql)
            *wal-snapshot-retention-pins* (make-hash-table :test #'eq)
            *wal-replication-slots* (make-hash-table :test #'equal)
            *wal-pending-deletes* '()
            *wal-pending-btree-split* nil
            *wal-output-stream* nil
            *wal-output-segment* nil
            *wal-explicit-write-frontier* nil
            *wal-async-flush-frontier* nil
            *wal-new-segments* '()
            *wal-test-pause-at* nil
            *wal-test-pause-relfilenode* nil
            *wal-test-pause-fired* nil)
      (unless checkpoint-lsn (wal-save-control-fields 0 0))
      (let ((fpw-marker-p nil) (logical-marker-p nil))
        (multiple-value-bind (end-lsn found-segments)
            (wal-scan (lambda (record)
                        (when (= (wal-record-type record) +wal-record-full-page-writes-change+)
                          (setf fpw-marker-p t))
                        (when (= (wal-record-type record) +wal-record-logical-decoding-status-change+)
                          (setf logical-marker-p t))))
          (setf *wal-end-lsn* end-lsn)
          (when (> end-lsn *wal-durable-lsn*)
            ;; Adopt only a complete, synced tail belonging to this insertion identity.
            (wal-sync-segments found-segments)
            (wal-save-durable-lsn end-lsn)))
        (with-wal-critical
          (wal-fpw-prepare-recovery snapshot fpw-marker-p)
          (wal-prepare-logical-policy-recovery snapshot logical-marker-p)))
      (setf *wal-test-pause-at*
            (let ((value (sb-ext:posix-getenv "PG_WAL_TEST_PAUSE_AT")))
              (and value (string-downcase value)))
            *wal-test-pause-relfilenode*
            (let ((value (sb-ext:posix-getenv "PG_WAL_TEST_PAUSE_RELATION")))
              (and value (parse-integer value :junk-allowed t)))))
    (values)))
