;;;; Prepare managed startup, enforce attachment state and retarget.

(in-package #:pg)

(defun physical-follow-prepare-managed-startup ()
  "Prepare a signal-managed standby under cold ownership before listeners start.
Enable streaming recovery and durably disable receipt while preserving the saved
endpoint, binding, owner and cleanup debt. Startup can then launch replay only;
an explicit retarget can attach a receiver later."
  (when (getf *physical-recovery-state* :standard-follow-managed-p)
    (unless (and *postmaster-data-lock* (postmaster-pid-owned-p) *wal-ready*
                 (zerop *n-connections*) (zerop *n-backends*)
                 (zerop *live-operation-depth*) (not *physical-follow-runtime*))
      (error "managed follow preparation requires owned startup before listeners"))
    (physical-follow-activate-standard-desired)
    (sb-thread:with-mutex (*physical-follow-command-lock*)
      (check-physical-recovery-worker-start)
      (unless *physical-receive-store*
        (when (eq :deferred (physical-recovery-enable-streaming))
          (error "managed standby streaming setup was deferred during startup")))
      (sb-thread:with-mutex (*reload-run-lock*)
        (with-live-operation-quiescence
          (check-physical-recovery-worker-start)
          (unless (and *physical-receive-store*
                       (eql 2 (getf *physical-recovery-state* :phase)))
            (error "managed follow preparation requires streaming recovery"))
          (physical-follow-check-startup-admission *physical-recovery-state*)
          (let* ((base (physical-recovery-verify-base-state))
                 (config (if (probe-file (physical-follow-config-path))
                             (physical-follow-read-config)
                             (physical-follow-unattached-config-for-base base)))
                 (state (physical-follow-controller-state config)))
            (when (or (physical-follow-cleanup-only-p config)
                      (getf state :preparing)
                      (and (fifth config) (not (eq :active (getf (fifth config) :phase)))))
              (error "managed follow startup requires reconciled standby metadata"))
            (physical-follow-check-unowned-bootstrap-base config base)
            (physical-follow-controller-check-current config)
            (setf (getf state :enabled) nil
                  config (physical-follow-with-controller config state))
            (physical-follow-controller-save-config config)
            (setf (getf *physical-recovery-state* :follow-startup-config) config)))))
    :prepared))

(defun physical-follow-ensure-attachment-state ()
  "Establish checked replay-only state before a first source attachment.
Preserve the unowned bootstrap reference; return :DEFERRED when streaming
recovery cannot yet be enabled. A failed first connection leaves replay running."
  (when (plusp *live-operation-depth*)
    (error "follow initialization requires its own operation admission"))
  (sb-thread:with-mutex (*physical-follow-command-lock*)
    (let ((config (when (probe-file (physical-follow-config-path))
                    (physical-follow-read-config))))
      (when (and config (not (physical-follow-unattached-p config)))
        (return-from physical-follow-ensure-attachment-state config))
      (check-physical-recovery-worker-start)
      (unless (recovery-in-progress-p)
        (error "follow initialization requires a verified recovery base"))
      (with-physical-follow-lock
        (when (or *physical-follow-operation* *physical-follow-controller-blocked-p*
                  *physical-follow-controller-stopping-p*)
          (error "native follow controller is busy or stopping")))
      (when (and config (getf (sixth config) :preparing))
        (error "follow initialization requires reconciled preparation"))
      (unless *physical-receive-store*
        (when (eq :deferred (physical-recovery-enable-streaming))
          (return-from physical-follow-ensure-attachment-state :deferred)))
      (sb-thread:with-mutex (*reload-run-lock*)
        (with-live-operation-quiescence
          (check-physical-recovery-worker-start)
          (unless (and (recovery-in-progress-p) *physical-receive-store*
                       (eql 2 (getf *physical-recovery-state* :phase)))
            (error "follow initialization requires streaming recovery"))
          (unless (equal config (when (probe-file (physical-follow-config-path))
                                  (physical-follow-read-config)))
            (error "follow configuration changed before initialization"))
          (let ((base (physical-recovery-verify-base-state)))
            (setf config (or config (physical-follow-unattached-config-for-base base)))
            (physical-follow-check-unowned-bootstrap-base config base)
            (physical-follow-controller-check-current config)
            (physical-follow-controller-save-config config))))
      (unless *physical-follow-runtime*
        (physical-follow-launch-replay-only config))
      config)))
