;;;; pgstat_relation.lisp -- cumulative analysis statistics at clean primary shutdown.
(in-package #:pg)

(defconstant +analyze-statistics-max-bytes+ (* 16 1024 1024))

(defun analyze-statistics-path ()
  (pgdata-path "global/pg_analyze.stat"))

(defun analyze-shutdown-key (metadata timeline checkpoint)
  "Tie the optional statistics image to one clean shutdown, as in pgstat.c."
  (when (eql +db-shutdowned+ (getf metadata :db-state))
    (list (getf metadata :system-id) timeline checkpoint (getf metadata :state-time))))

(defun analyze-target-key (target)
  (autovacuum-job-key (maintenance-survey-target-database target)
                      (maintenance-survey-target-table target)
                      (maintenance-survey-target-node target)
                      (maintenance-survey-target-toast-oid target)))

(defun analyze-statistics-targets ()
  "Persist counters for physical heaps and storage-free RANGE parents."
  (maintenance-survey-inventory :include-partition-parents-p t))

(defun analyze-statistics-records ()
  "The postmaster has drained clients and joined the maintenance worker."
  (loop for target in (analyze-statistics-targets)
        for node = (maintenance-survey-target-node target)
        for entry = (gethash node *maintenance-counters*)
        for stats = (and entry (maintenance-counters-analyze entry))
        when (and stats (or (plusp (analyze-counters-changes stats))
                            (plusp (analyze-counters-count stats))
                            (plusp (analyze-counters-auto-count stats))))
          collect (list (analyze-target-key target)
                        (analyze-counters-changes stats)
                        (analyze-counters-count stats) (analyze-counters-last stats)
                        (analyze-counters-total-ms stats)
                        (analyze-counters-auto-count stats) (analyze-counters-last-auto stats)
                        (analyze-counters-total-auto-ms stats))))

(defun save-analyze-statistics ()
  "A missing stats file costs a fresh count. It must not prevent clean shutdown."
  (handler-case-nonfatal
   (let ((key (analyze-shutdown-key *wal-control-metadata* *wal-insert-timeline*
                                    *wal-checkpoint-lsn*)))
     (when key
       (wal-atomic-write-bytes
        (analyze-statistics-path)
        (metadata-literal-envelope-image
         "PGANALYZE1" (list key (analyze-statistics-records))
         +analyze-statistics-max-bytes+ "analysis statistics")
        :mode #o600)))
   (condition (format *error-output* "~&could not save analysis statistics: ~a~%" condition)))
  (values))

(defun decode-analyze-statistics (bytes shutdown-key)
  "Validate every record before installing any counters. Physical vacuum
estimates are rebuilt by the startup survey, including for restored heaps."
  (destructuring-bind (key records)
      (metadata-literal-envelope-read "PGANALYZE1" bytes +analyze-statistics-max-bytes+
                                      "analysis statistics")
    (unless (equal key shutdown-key)
      (error "stale analysis statistics"))
    (let ((live (make-hash-table :test #'equal))
          (restored (make-hash-table :test #'eql)))
      (dolist (target (analyze-statistics-targets))
        (setf (gethash (analyze-target-key target) live) (maintenance-survey-target-node target)))
      (dolist (record records)
        (destructuring-bind (identity changes count last total-ms auto-count last-auto auto-ms) record
          (let ((node (gethash identity live)))
            (unless (and node (not (gethash node restored))
                         (typep changes '(unsigned-byte 63))
                         (typep count '(unsigned-byte 63))
                         (typep auto-count '(unsigned-byte 63))
                         (typep total-ms '(unsigned-byte 63))
                         (typep auto-ms '(unsigned-byte 63))
                         (if (zerop count) (null last) (typep last '(signed-byte 64)))
                         (if (zerop auto-count) (null last-auto) (typep last-auto '(signed-byte 64))))
              (error "invalid analysis statistics record"))
            (setf (gethash node restored)
                  (make-maintenance-counters
                   :analyze (make-analyze-counters :changes changes :count count :last last
                                                   :total-ms total-ms :auto-count auto-count
                                                   :last-auto last-auto :total-auto-ms auto-ms))))))
      restored)))

(defun restore-analyze-statistics (shutdown-key)
  "Restore only after ordinary clean primary startup, before worker admission.
Consume the image after the durable startup mark, including on failed reads.
A crash or promotion starts with empty counters and a fresh vacuum survey."
  (let ((path (analyze-statistics-path)))
    (clrhash *maintenance-counters*)
    (handler-case-nonfatal
     (when (and shutdown-key (probe-file path))
       (setf *maintenance-counters*
             (decode-analyze-statistics
              (read-bounded-regular-file path +analyze-statistics-max-bytes+) shutdown-key)))
     (condition (format *error-output* "~&ignoring analysis statistics: ~a~%" condition)))
    (dolist (file (list path (make-pathname :type "tmp" :defaults path)))
      (handler-case-nonfatal
       (when (probe-file file) (sb-posix:unlink (namestring file)))
       (condition (format *error-output* "~&could not remove ~a: ~a~%" file condition)))))
  (values))
