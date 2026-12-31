;;;; Install server settings, open storage and run the postmaster.

(in-package #:pg)

(defun initialize-statement-statistics (settings)
  "Install the process-local statistics store before admitting connections."
  (setf *statement-statistics-store*
        (when (startup-setting-value settings "pg_stat_statements.enabled")
          (make-statement-statistics-store
           (startup-setting-value settings "pg_stat_statements.max")
           (startup-setting-value settings "pg_stat_statements.max_text_bytes")))))

(defun open-postmaster-storage (imported imported-startup primary-ready)
  "Open the selected role and complete startup-only recovery work
before enabling background services or admitting connections."
  (unless primary-ready
    (if imported
        (logical-slot-imported-startup-check-policy)
        (physical-reseed-follow-check-ordinary-startup))
    (if imported
        (progn
          (initialize-primary-storage :imported-startup imported-startup)
          (physical-backup-cleanup-stages))
        (if (recovery-in-progress-p)
            (physical-recovery-open-storage)
            (initialize-primary-storage))))
  (when (recovery-in-progress-p)
    (physical-backup-lease-load-records)
    (physical-backup-lease-load-standby-pins))
  (physical-export-origin-load)
  (physical-backup-lease-reconcile-startup)
  (physical-rewind-cleanup-stages-at-startup *physical-backup-lease-records*)
  (physical-restore-cleanup-owned-stages-at-startup)
  (if imported
      (logical-slot-imported-startup-check-policy)
      (progn
        (archive-recovery-startup)
        (physical-follow-prepare-managed-startup))))

(defun finish-archive-recovery-startup ()
  "Honor the durable target before opening any listener.
The cold postmaster has no clients or workers. Use normal standby shutdown
to save a clean restartpoint, or normal promotion to own the child fork."
  (let ((plan (getf *physical-recovery-state* :archive-plan)))
    (when plan
      (ecase (recovery-target-action (archive-recovery-plan-target plan))
        (:pause (setf *physical-replay-paused-p* t))
        (:shutdown
         (physical-recovery-prepare-shutdown)
         (admin-log "shutting down at recovery target")
         (sb-ext:exit :code 0))
        (:promote
         (let ((result (physical-recovery-promote)))
           (unless (integerp result)
             (error "could not promote at recovery target: ~s" result))))))))

(defun main ()
  ;; Preflight policy before ownership, then initialize it after owning PGDATA.
  ;; Install resource limits before recovery, and check or report them before listen.
  ;; Read process flags here so a preloaded image honors its launch environment.
  (setf *port-positional-relation-io-p*
        (equal (uiop:getenv "PG_LISP_EXPERIMENTAL_POSITIONAL_RELATION_IO") "1")
        *wal-lz4-maintenance-mode*
        (let ((mode (uiop:getenv "PG_LISP_EXPERIMENTAL_WAL_LZ4")))
          (cond ((equal mode "1") :all)
                ((equal mode "spill") :spill)))
        *wal-batch-page-writes-p*
        (equal (uiop:getenv "PG_LISP_EXPERIMENTAL_WAL_BATCH_WRITES") "1"))
  (let ((arguments (cdr sb-ext:*posix-argv*)))
    (when (equal (first arguments) "--single")
      (run-offline-primary-recovery (rest arguments)))
    (when (equal (first arguments) "--initdb-native")
      (run-native-initdb (rest arguments)))
    (startup-handle-meta-request arguments))
  ;; SBCL sizes the default allocation interval from its reserved dynamic
  ;; space. Bound transient server allocations between collections while
  ;; preserving a smaller interval already selected by the runtime.
  (setf (sb-ext:bytes-consed-between-gcs)
        (min (sb-ext:bytes-consed-between-gcs) (* 32 1024 1024)))
  (multiple-value-bind (host port pgdata control-port control-socket
                        swank-port swank-bind-address temp-file-limit-bytes
                        sort-arena-limit-bytes max-slot-wal-keep-bytes startup-settings startup-native startup-overrides)
      (parse-args (cdr sb-ext:*posix-argv*))
    (setf *pgdata* (directory-pathname pgdata)
          *query-temp-file-limit-bytes* temp-file-limit-bytes
          *query-sort-arena-limit-bytes* sort-arena-limit-bytes
          *max-slot-wal-keep-bytes* max-slot-wal-keep-bytes)
    (let ((imported (logical-slot-copy-imported-startup-candidate-p))
          (imported-startup nil))
      (unless imported (logical-slot-copy-preflight-startup))
      (authentication-preflight-startup startup-settings)
      (startup-install-initial-settings startup-settings startup-native startup-overrides)
      (startup-install-resource-capacity startup-settings)
      (initialize-statement-statistics startup-settings)
      (sb-sys:enable-interrupt sb-unix:sigusr1 #'request-physical-promotion)
      ;; Convert an exact-fork former primary under offline ownership before PID
      ;; publication; ordinary adoption retirement still runs under postmaster ownership.
      (unless imported (physical-patroni-adoption-before-startup startup-settings))
      ;; Observe before PID repair and consume terminal retirement under ownership
      ;; before mutable bootstrap or storage initialization begins.
      (if imported
          (setf imported-startup (logical-slot-imported-own-startup host port))
          (physical-reseed-follow-own-startup host port))
      (unless imported
        (logical-slot-copy-owned-startup)
        (physical-backup-cleanup-stages))
      ;; Complete authentication using the captured inputs after PGDATA ownership.
      ;; Do not reread configuration files or reinstall startup resource capacity.
      (startup-complete-authentication)
      (if imported
          (logical-slot-imported-startup-check-policy)
          (physical-promotion-initialize-requests))
      (physical-promotion-test-point :after-promotion-request-initialization)
      ;; Reject an unsupported SBCL before pending reconstruction can open storage.
      (call-with-query-sort-arena (lambda (arena) (declare (ignore arena))))
      ;; Check the selected startup policy again before bootstrap and storage.
      ;; Imported startup uses its local evidence; ordinary startup checks retirement.
      (if imported
          (logical-slot-imported-startup-check-policy)
          (physical-reseed-follow-check-ordinary-startup))
      (let ((primary-ready (and (not imported)
                                (eq :primary-ready (physical-bootstrap-check-startup)))))
        (initialize-query-temp-storage)
        (capture-server-streams)
        (open-postmaster-storage imported imported-startup primary-ready)
        (if (recovery-in-progress-p)
            (physical-recovery-check-resource-readiness)
            (progn
              (wal-report-installed-resource-capacity)
              (wal-note-primary-ready)))
        (if primary-ready
            ;; Cold promotion already installed the source identity.
            (assert (nth-value 0 (sync-replication-configuration-state)))
            (with-live-operation-quiescence
              (sync-replication-new-source-incarnation)))
        (if (recovery-in-progress-p)
            (finish-archive-recovery-startup)
            (start-primary-wal-writer))
        (enable-reload)
        (enable-shutdown-handlers)
        (start-wal-archiver)
        (start-swank-listener swank-port swank-bind-address)
        (start-control-plane :port control-port :socket-path control-socket)
        (if imported
            (start-postmaster-recovery-workers :imported-primary t)
            (start-postmaster-recovery-workers))
        (start-maintenance-scheduler)
        (format t "~&pg-lisp: minimal PostgreSQL-compatible server~%")
        (format t "pg-lisp: data directory ~a~%" *pgdata*)
        (format t "pg-lisp: listening on ~a:~a~%" host port)
        (finish-output)
        (serve host port)
        (unless *physical-slot-cold-cleanup-owner*
          (handler-case (prepare-postmaster-shutdown)
            (primary-clean-publication-fenced ()
              (assert *physical-slot-cold-cleanup-owner*))))
        (when *physical-slot-cold-cleanup-owner*
          (loop (sleep 1)))
        (admin-log "database system is shut down")
        (sb-ext:exit :code 0)))))
