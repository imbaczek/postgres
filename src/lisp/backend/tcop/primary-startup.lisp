;;;; Initialize or replay primary storage and run offline recovery or cluster initialization.

(in-package #:pg)

(defun check-primary-storage-startup-context (gate-owner ownership)
  ;; The drained gate, postmaster ownership, absence of retained readers, and
  ;; retired storage are separate requirements.  Ownership of PGDATA alone
  ;; does not establish source, history, or lifetime eligibility.
  (check-live-operation-startup-quiescence gate-owner)
  (postmaster-check-ownership ownership)
  (when (physical-recovery-reader-conflict-p)
    (error "primary storage startup requires no retained readers or idle transactions"))
  (startup-check-retired-storage)
  (values))

(defun check-primary-feedback-after-replay (reset-boundary)
  "Reject retained feedback when startup cannot account for its transaction status."
  (let* ((next (next-full-xid))
         (epoch-start (xid-epoch-start (min next +max-xid+)))
         (boundary (max (or reset-boundary 0)
                        (if (> next epoch-start)
                            epoch-start
                            (- epoch-start +xid-cycle+))))
         (oldest (wal-limit-xmin-by-physical-feedback (max boundary epoch-start) :include-catalog t)))
    (when (< oldest boundary)
      (error "retained physical feedback precedes the recovered transaction status boundary"))
    ;; At the first XID of an epoch, a checkpoint can hide a completed reset.
    ;; A checkpoint with an old active XID predates the reset, which waits
    ;; for all old transactions to end.
    (when (and (< oldest epoch-start)
               (= next epoch-start)
               (plusp *wal-checkpoint-lsn*)
               (>= (or (getf *wal-checkpoint-snapshot* :next-xid) epoch-start)
                   epoch-start)
               (not (< 0 (or (getf *wal-checkpoint-snapshot* :oldest-active-xid) 0)
                       epoch-start)))
      (error "cannot verify retained physical feedback across the checkpoint's XID epoch boundary"))))

(defun primary-storage-bootstrap-p ()
  "Recognize a new cluster before startup creates any storage files."
  (not (or (some #'probe-file (list (pgdata-path "PG_VERSION") (control-path)
                                    (wal-control-path) (catalog-path) (clog-path)))
           (directory-entry-names (pgdata-path "base/") :follow-symlinks t)
           (wal-segment-entry-names))))

(defun replay-primary-wal ()
  "Publish replay progress only after redo and archive reconciliation.
Return the reset boundary needed to validate retained standby feedback."
  (multiple-value-bind (reset-boundary terminal) (wal-recover)
    (when (startup-primary-wal-archive-enabled-p)
      (with-wal-critical (wal-archive-try-reconcile-ready-under-lock)))
    (setf *last-replay-lsn* terminal)
    reset-boundary))

(defun initialize-primary-storage (&key imported-startup)
  "Initialize a cold or promoted primary from its durable WAL/control checkpoint.
Hold the drained admission gate and borrow the real postmaster ownership."
  (call-with-live-operation-startup-quiescence
   (lambda (gate-owner)
     (call-with-postmaster-ownership
      (lambda (ownership)
        ;; Recheck imported evidence under ownership immediately before WAL
        ;; mutation.  The normal typed slot loader runs before catalog startup.
        (check-primary-storage-startup-context gate-owner ownership)
        (when imported-startup
          (logical-slot-imported-startup-check-owned imported-startup))
        (let* ((initialize (primary-storage-bootstrap-p))
               (catalog (unless initialize (load-catalog)))
               (shutdown-key nil))
          (unless initialize
            (unless (probe-file (clog-path))
              (error "transaction status file ~a is missing" (clog-path)))
            (multiple-value-bind (checkpoint durable snapshot timeline checkpoint-id namespace metadata)
                (wal-read-control-fields)
              (declare (ignore durable snapshot checkpoint-id namespace))
              (check-primary-catalog-identity catalog metadata)
              (unless imported-startup
                (setf shutdown-key (analyze-shutdown-key metadata timeline checkpoint)))))
          (wal-mark-primary-startup)
          (wal-init)
          (xact-init :initialize initialize)
          (let* ((*smgr-redo-existing-main-forks*
                   (and catalog (catalog-physical-relfilenode-set catalog)))
                 (reset-boundary (replay-primary-wal)))
            ;; Replay can change the state checked above. Check again before
            ;; restoring slots, which can also remove temporary slot files.
            (check-primary-storage-startup-context gate-owner ownership)
            (let ((selections (when imported-startup
                                (logical-slot-imported-restore-startup-retained
                                 gate-owner ownership (getf (getf imported-startup :inputs) :proof)))))
              (wal-load-replication-slots :gate-owner gate-owner :ownership ownership)
              (check-primary-feedback-after-replay reset-boundary)
              (when imported-startup
                (logical-slot-imported-check-startup-retained
                 gate-owner ownership (getf (getf imported-startup :inputs) :proof)
                 selections :collect))))
          (if initialize (catalog-init :initialize t) (catalog-init))
          (restore-analyze-statistics shutdown-key)
          (wal-ensure-directory-durable (merge-pathnames "base/" *pgdata*))
          (physical-backup-lease-load-records)
          (physical-source-pin-load)
          (catalog-remove-orphan-relations)
          (complete-xid-wraparound)))))))

(defun offline-primary-recovery-options (arguments)
  "Parse the supported single-user recovery arguments and settings.
Require -D DATADIR and template1. Pass supported -c NAME=VALUE settings through.
Consume the archive_mode=on and archive_command=false overrides."
  (unless (and (cddr arguments)
               (equal (first arguments) "-D")
               (plusp (length (second arguments)))
               (equal (car (last arguments)) "template1"))
    (error "offline recovery expects --single -D DATADIR [OPTIONS] template1"))
  (let ((options (list "-D" (second arguments))))
    (loop for (flag setting) on (butlast (cddr arguments)) by #'cddr
          do (unless (and (equal flag "-c") setting)
               (error "offline recovery options must use -c NAME=VALUE"))
             (cond
               ((uiop:string-prefix-p "archive_mode=" setting)
                (unless (equal setting "archive_mode=on")
                  (error "offline recovery requires archive_mode=on")))
               ((uiop:string-prefix-p "archive_command=" setting)
                (unless (equal setting "archive_command=false")
                  (error "offline recovery requires archive_command=false")))
               (t (setf options (nconc options (list flag setting))))))
    options))

(defun offline-primary-recovery-check-before-pid ()
  "Under the directory lock, admit only an initialized ordinary primary.
Check recovery control, recovery signals and startup fences before changing PID metadata."
  (wal-check-serving-namespace-before-pid)
  (when (or (physical-recovery-read-signal-mode)
            (physical-adoption-path-present-p (physical-recovery-control-path)))
    (error "offline primary recovery requires no standby or promotion recovery state"))
  (logical-slot-copy-preflight-startup)
  (physical-reseed-follow-check-ordinary-startup)
  (let ((state (getf (native-control-read *pgdata*) :db-state)))
    (unless (member state (list +db-shutdowned+ +db-shutdowning+
                                +db-in-crash-recovery+ +db-in-production+))
      (error "offline recovery requires an initialized ordinary primary"))))

(defun run-offline-primary-recovery (arguments)
  "Recover an existing primary offline with empty standard input.
Own PGDATA before storage startup and redo, then load the export origin and
publish a durable clean shutdown. Suppress checkpoint-driven WAL recycling
throughout replay and shutdown."
  (unless (eq (read-char *standard-input* nil :eof) :eof)
    (error "offline primary recovery requires empty input"))
  (multiple-value-bind (host port pgdata control-port control-socket
                        swank-port swank-bind-address temp-file-limit-bytes
                        sort-arena-limit-bytes max-slot-wal-keep-bytes startup-settings startup-native startup-overrides)
      (parse-args (offline-primary-recovery-options arguments))
    (declare (ignore control-port control-socket swank-port swank-bind-address
                     temp-file-limit-bytes sort-arena-limit-bytes))
    (let ((*max-slot-wal-keep-bytes* max-slot-wal-keep-bytes)
          (*wal-shutdown-defer-recycling* t)
          (*shutdown-finalizing-p* t))
      (startup-install-initial-settings startup-settings startup-native startup-overrides)
      (startup-install-resource-capacity startup-settings)
      (call-with-physical-reseed-offline-startup
       (directory-pathname pgdata)
       (lambda ()
         (postmaster-own-data-directory
          host port :existing-only t :startup-before-pid #'offline-primary-recovery-check-before-pid)
         (initialize-primary-storage)
         (physical-export-origin-load)
         (prepare-primary-shutdown)
         (save-analyze-statistics)))))
  (sb-ext:exit :code 0))

(defun native-initdb-check-stage (directory allowed)
  "Reject any unexpected entry, including hidden files and dangling symlinks."
  (unless (and (probe-file directory)
               (equal (directory-entry-names directory :maximum-entries (length allowed)) allowed))
    (error "native initialization requires an empty private staging directory")))

(defun run-native-initdb (arguments)
  "Build a clean primary in a fresh staging directory without starting listeners."
  (let* ((checksums (member "--data-checksums" arguments :test #'equal))
         (startup-arguments (remove "--data-checksums" arguments :test #'equal)))
    (unless (and (= (length arguments) (if checksums 3 2))
                 (= (length startup-arguments) 2)
                 (equal (first startup-arguments) "-D"))
      (error "native initialization requires -D STAGE and optional --data-checksums"))
    (let ((directory (directory-pathname (second startup-arguments))))
      (native-initdb-check-stage directory nil)
      (multiple-value-bind (host port pgdata control-port control-socket swank-port swank-bind-address
                            temp-file-limit sort-arena-limit max-slot-wal-keep-bytes settings native overrides)
          (parse-args startup-arguments)
        (declare (ignore pgdata control-port control-socket swank-port swank-bind-address
                         temp-file-limit sort-arena-limit max-slot-wal-keep-bytes))
        (let ((*shutdown-finalizing-p* t))
          (call-with-physical-reseed-offline-startup
           directory
           (lambda ()
             (authentication-preflight-startup settings)
             (startup-install-initial-settings settings native overrides)
             (startup-install-resource-capacity settings)
             (postmaster-own-data-directory host port :startup-before-pid
                                            (lambda () (native-initdb-check-stage directory '(".pg_lisp.lock"))))
             (startup-complete-authentication)
             (initialize-primary-storage)
             (when checksums
               (setf *wal-control-metadata*
                     (append (make-wal-control-metadata
                              (catalog-system-identifier) +db-in-production+)
                             (list :page-checksum-version 1))))
             (prepare-primary-shutdown)
             (with-open-file (stream (merge-pathnames "postgresql.conf" directory)
                                     :direction :output :if-exists :error)
               (write-line "# Native pg-lisp configuration." stream)
               (fsync-stream stream))
             (fsync-directory directory)))))))
  (sb-ext:exit :code 0))
