;;;; Publish transition intent, reconcile recovery and report attachment state.

(in-package #:pg)

(defun physical-follow-operation-intent (operation view)
  "Stop the old runtime and save preparation intent before contacting PREPARE.
Hold command exclusion; snapshot under reload and live-operation quiescence.
The preparation entry records the selected owner before the RPC. Once accepted,
that owner stays with the pin until a new publication, not a later reconnect.
Worker stop and join happen before the generation-fenced intent write."
  (sb-thread:with-mutex (*physical-follow-command-lock*)
    (let ((current (physical-follow-operation-current-config operation)))
      (setf (physical-follow-operation-config operation) current)
      (handler-case (physical-follow-quiesce-runtime)
        (error (condition) (setf *physical-recovery-failed-p* t) (error condition)))
      (setf (getf (physical-follow-operation-context operation) :stopped) t)
      (sb-thread:with-mutex (*reload-run-lock*)
        (with-live-operation-quiescence
          (physical-follow-operation-check operation)
          (let* ((snapshot (physical-follow-controller-snapshot view))
                 (state (physical-follow-controller-state current))
                 (slot (physical-follow-fresh-attempt-name (physical-follow-operation-prefix operation) current))
                 (entry (physical-follow-preparation-entry operation slot (getf snapshot :coordinates)))
                 (intent nil))
            (setf (getf state :preparing) entry
                  intent (physical-follow-with-controller current state))
            (physical-follow-config-image (physical-follow-abandon-preparation-config intent))
            (let ((preview (physical-follow-operation-source-state operation state)))
              (if (physical-follow-unattached-p intent)
                  (progn
                    (remf preview :mode)
                    (setf (getf preview :preparing) nil)
                    (physical-follow-config-image
                     (physical-follow-with-controller
                      (list 1 (getf entry :host) (getf entry :port) (getf entry :pin) nil)
                      preview)))
                  (physical-follow-config-image
                   (physical-follow-with-controller intent preview))))
            (with-physical-follow-controller-publication (obsolete)
              (physical-follow-operation-check operation)
              (setf (getf (physical-follow-operation-context operation) :intent-write) t)
              (physical-follow-controller-save-config intent)
              (setf (physical-follow-operation-config operation) intent
                    (getf (physical-follow-operation-context operation) :intent) t)
              (physical-follow-test-point :after-controller-intent)
              (values entry snapshot))))))))

(defun physical-follow-operation-publish (operation view entry anchor)
  "Recheck a fresh snapshot and publish pending then active binding under quiescence.
A restartpoint can advance during the RPC; use the final durable witness. Queue
the old source before publication; its remote acknowledgment is not required.
With workers quiesced, strictly validate the candidate before writing pending
state. Receipt resumes only after activation. The generation is checked again
under command and reload exclusion before durable publication. After attaching
the active source, retire old synchronous replication proof before marking the
transition complete. Command, reload, quiescence and generation exclusion
protect the publication in that order; sender notification follows fence release."
  (sb-thread:with-mutex (*physical-follow-command-lock*)
    (sb-thread:with-mutex (*reload-run-lock*)
      (with-live-operation-quiescence
        (physical-follow-operation-check operation)
        (unless (equal (physical-follow-operation-config operation) (physical-follow-read-config))
          (error "native follow intent changed during source preparation"))
        (let* ((snapshot (physical-follow-controller-snapshot view))
               (request (getf snapshot :coordinates))
               (old (physical-follow-operation-config operation))
               (binding (physical-follow-controller-plan snapshot anchor view))
               (state (physical-follow-remember-config-timeline old))
               (retired (physical-follow-current-retirement old (getf snapshot :base)))
               (pending nil))
          (unless (and (equal request (getf entry :request))
                       (equal (getf anchor :history-text) (getf view :history-text)))
            (error "native follow prefix or source history changed during preparation"))
          (remf state :mode)
          (setf state (physical-follow-remember-timeline
                       (physical-follow-operation-source-state operation state)
                       (getf anchor :source-timeline)))
          (setf (getf state :preparing) nil
                (getf state :enabled) t
                state (if retired (physical-follow-enqueue-cleanup state retired) state)
                pending (physical-follow-with-controller
                         (list 1 (getf entry :host) (getf entry :port) (getf entry :pin) binding) state))
          (let ((candidate
                  (if (equal (getf binding :before) (getf binding :after))
                      (physical-follow-copy-checked-store *physical-receive-store*)
                      (sb-thread:with-mutex ((physical-store-mutex *physical-receive-store*))
                        (physical-store-follow-candidate
                         *physical-receive-store* (getf binding :before)
                         (getf binding :applied) (getf binding :required) (getf view :child)
                         (getf view :child-history)
                         (coerce (getf anchor :eor-octets) '(vector (unsigned-byte 8))))))))
            (physical-follow-validate-candidate-replay candidate (getf snapshot :base) binding))
          (with-physical-follow-controller-publication (obsolete)
            (physical-follow-operation-check operation)
            (setf (getf (physical-follow-operation-context operation) :pending-write) t)
            (physical-follow-controller-save-config pending)
            (physical-follow-test-point :after-controller-pending)
            (let ((active (physical-follow-reconcile-pending-store
                           *physical-receive-store* (getf snapshot :base) pending)))
              (physical-follow-check-active-state *physical-receive-store* (getf snapshot :base) active)
              (setf *physical-recovery-state*
                    (physical-recovery-attach-selected-store *physical-recovery-state* *physical-receive-store*)
                    (getf *physical-recovery-state* :receive-lsn)
                    (physical-store-flushed-lsn *physical-receive-store*))
              (multiple-value-bind (source retired-owners)
                  (sync-replication-new-source-incarnation :defer-notifications t)
                (declare (ignore source))
                (setf obsolete retired-owners))
              (setf (getf (physical-follow-operation-context operation) :committed) t
                    (physical-follow-operation-result operation) active)
              active)))))))

(defun physical-follow-operation-recover (operation)
  "Queue a saved preparation and restore the old workers when safe.
A superseded or cancelled operation still cleans up its exact saved preparation
when the saved config matches. Current authority, shutdown and promotion state
determine whether receipt may be restored. Validate the store after releasing the recovery fence;
worker publication takes its own fence. Ambiguous publication failures fence
recovery for restart reconciliation."
  (let ((context (physical-follow-operation-context operation)))
    (cond
      ((getf context :committed) nil)
      ((or (getf context :pending-write)
           (and (getf context :intent-write) (not (getf context :intent))))
       (setf *physical-recovery-failed-p* t))
      ((and (getf context :stopped) (not *physical-recovery-failed-p*))
       (sb-thread:with-mutex (*physical-follow-command-lock*)
         (let ((config (physical-follow-operation-config operation)))
           (sb-thread:with-mutex (*reload-run-lock*)
             (with-live-operation-quiescence
               (with-physical-follow-controller-publication (obsolete)
                 (unless (equal config (physical-follow-read-config))
                   (error "follow configuration changed before transition recovery"))
                 (when (getf context :intent)
                   (setf config (physical-follow-abandon-preparation-config config))
                   (physical-follow-controller-save-config config)
                   (setf (physical-follow-operation-config operation) config)))
               (physical-follow-controller-check-current config)))
           (unless (or (not (physical-follow-generation-current-p (getf context :generation)))
                       *physical-follow-controller-blocked-p*
                       *physical-follow-controller-stopping-p*
                       (physical-follow-operation-cancelled-p operation)
                       *physical-shutdown-state* *physical-promotion-stopping-p*
                       (shutdown-in-progress-p))
             (if (physical-follow-controller-enabled-p config)
                 (physical-follow-launch config (getf context :generation) (getf context :configured-p))
                 (physical-follow-launch-replay-only config (getf context :generation)
                                                     (getf context :configured-p))))))))))

(defun physical-follow-operation-cancelled-condition-p (operation condition)
  "Treat a stopped client as cancellation only when OPERATION was cancelled."
  (or (typep condition 'physical-follow-generation-changed)
      (typep condition 'physical-follow-controller-cancelled)
      (and (typep condition 'physical-client-stopped)
           (with-physical-follow-lock
             (or (physical-follow-operation-cancelled-p operation)
                 (not (physical-follow-generation-current-p
                       (getf (physical-follow-operation-context operation) :generation))))))))

(defun physical-follow-wait-for-policy
    (runtime reason &optional retry-source (generation (and runtime (physical-follow-runtime-generation runtime))) operation)
  "Stop receipt under command exclusion; preserve replay and its pause state.
Only an eligible source retry schedules another automatic discovery. Join receipt
outside the generation fence, then publish the transition only while the runtime
and operation still own it."
  (unless (sb-thread:holding-mutex-p *physical-follow-command-lock*)
    (error "policy wait requires follow command exclusion"))
  (when (and runtime (eq runtime *physical-follow-runtime*))
    (physical-follow-quiesce-receiver)
    (call-with-physical-follow-generation-fence
     (lambda ()
       (with-physical-follow-lock
         (when (and (eq runtime *physical-follow-runtime*)
                    (physical-follow-generation-current-p generation)
                    (or (null operation) (physical-follow-operation-owner-current-p operation)))
           (sb-sys:without-interrupts
             (setf (physical-follow-runtime-transition runtime)
                   (if retry-source (list :waiting reason :retry-source t) (list :waiting reason)))
             (when retry-source
               (setf *physical-follow-auto-error* nil
                     *physical-follow-auto-retry-after*
                     (+ (get-internal-real-time) internal-time-units-per-second))))))))
    :replay-only))

(defun physical-follow-operation-not-attached (operation decision)
  "Return a non-attach result without granting source or binding authority.
Recheck cancellation before changing runtime state and before publishing the
result; restore stopped workers when needed."
  (when (getf (physical-follow-operation-context operation) :stopped)
    (physical-follow-operation-recover operation))
  (physical-follow-operation-check operation)
  (let ((reason (getf decision :reason)))
    (when (or (eq :replay-only (getf decision :action))
              (getf (physical-follow-operation-context operation) :automatic-p))
      (sb-thread:with-mutex (*physical-follow-command-lock*)
        (physical-follow-operation-check operation)
        (unless *physical-follow-runtime*
          (let ((config (physical-follow-read-config)))
            (if (physical-follow-controller-enabled-p config)
                (physical-follow-launch config (getf (physical-follow-operation-context operation) :generation))
                (let ((context (physical-follow-operation-context operation)))
                  (physical-follow-launch-replay-only config (getf context :generation)
                                                      (getf context :configured-p))))))
        (physical-follow-wait-for-policy
         *physical-follow-runtime* reason
         (and (getf (physical-follow-operation-context operation) :automatic-p)
              (getf decision :retry-source))
         (getf (physical-follow-operation-context operation) :generation) operation)))
    (call-with-physical-follow-generation-fence
     (lambda ()
       (sb-sys:without-interrupts
         (physical-follow-operation-check operation)
         (setf (physical-follow-operation-result operation) (list :not-attached :reason reason)))))))
