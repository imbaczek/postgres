;;;; Run, cancel and join one transition outside admission and lifecycle locks.

(in-package #:pg)

(defun physical-follow-operation-run (operation)
  "Run source preparation and publish results only for the current operation.
Socket I/O and client close stay outside the generation fence. An old operation
cannot replace the current operation's result or automatic error state."
  (let ((client nil))
    (unwind-protect
         (handler-case
             (progn
               (physical-follow-operation-initial-config operation)
               (let ((local (getf (physical-follow-operation-context operation) :local-decision)))
                 (when (eq :replay-only (getf local :action))
                   (return-from physical-follow-operation-run
                     (physical-follow-operation-not-attached operation local))))
               (setf client (physical-follow-operation-connect operation))
               (let ((view (physical-follow-controller-source-view
                            client (getf (physical-follow-operation-context operation) :timeline-policy)
                            (lambda (timeline system-id)
                              (physical-follow-operation-remember-source operation timeline system-id)))))
                 (unless (eq :attach (getf view :action))
                   (return-from physical-follow-operation-run
                     (physical-follow-operation-not-attached operation view)))
                 (multiple-value-bind (entry snapshot) (physical-follow-operation-intent operation view)
                   (declare (ignore snapshot))
                   (let ((anchor (sb-ext:with-timeout *physical-follow-prepare-timeout*
                                   (pg-client-native-prepare client (getf entry :pin) (getf entry :request)))))
                     (physical-follow-test-point :after-controller-proof)
                     (physical-follow-operation-publish operation view entry anchor))))
               (sb-thread:with-mutex (*physical-follow-command-lock*)
                 (physical-follow-operation-check operation)
                 (let ((current (physical-follow-read-config)))
                   (unless (equal (physical-follow-effective-config current)
                                  (physical-follow-effective-config (physical-follow-operation-result operation)))
                     (error "active follow configuration changed before worker launch"))
                   (physical-follow-launch current
                                           (getf (physical-follow-operation-context operation) :generation)
                                           (getf (physical-follow-operation-context operation) :configured-p))))
               (call-with-physical-follow-generation-fence
                (lambda ()
                  (sb-sys:without-interrupts
                    (physical-follow-operation-check operation)
                    (setf *physical-follow-auto-error* nil
                          (physical-follow-operation-result operation) :started)))))
           (physical-follow-route-unavailable (condition)
             (handler-case
                 (physical-follow-operation-not-attached
                  operation (list :action :unavailable :reason (physical-follow-route-reason condition)))
               (error (recovery-error)
                 (setf (physical-follow-operation-error operation) recovery-error)
                 (unless (or (physical-follow-operation-cancelled-condition-p operation recovery-error)
                             (typep recovery-error 'physical-recovery-worker-shutdown))
                   (setf *physical-recovery-failed-p* t)))))
           ((or error sb-ext:timeout) (condition)
             (setf (physical-follow-operation-error operation) condition)
             (when (and (getf (physical-follow-operation-context operation) :committed)
                        (not (or (physical-follow-operation-cancelled-condition-p operation condition)
                                 (typep condition 'physical-recovery-worker-shutdown))))
               (setf *physical-recovery-failed-p* t))
             (handler-case (physical-follow-operation-recover operation)
               (error (recovery-error)
                 (unless (or (physical-follow-operation-cancelled-condition-p operation recovery-error)
                             (typep recovery-error 'physical-recovery-worker-shutdown))
                   (setf *physical-recovery-failed-p* t)
                   (admin-log "native follow transition recovery failed: ~a" recovery-error))))
             (physical-follow-controller-record-error :transition condition operation)
             (call-with-physical-follow-generation-fence
              (lambda ()
                (with-physical-follow-lock
                  (when (physical-follow-operation-owner-current-p operation)
                    (sb-sys:without-interrupts
                      (unless (or (getf (physical-follow-operation-context operation) :configured-p)
                                  (physical-client-retryable-condition-p condition)
                                  (typep condition 'physical-follow-observation-save-failed)
                                  (physical-follow-operation-cancelled-p operation))
                        (setf *physical-follow-auto-error*
                              (list (and (physical-follow-operation-config operation)
                                         (physical-follow-effective-config (physical-follow-operation-config operation)))
                                    (princ-to-string condition))))
                      (setf *physical-follow-auto-retry-after*
                            (+ (get-internal-real-time) internal-time-units-per-second)))))))))
      (physical-client-close client)
      (with-physical-follow-lock
        (setf (physical-follow-operation-client operation) nil)
        (when (eq operation *physical-follow-operation*)
          (setf *physical-follow-operation* nil))))))

(defun physical-follow-start-operation (host port prefix &optional runtime profile (slot :inherit) generation configured-p)
  "Start a transition with a snapshot of the requested public slot.
:INHERIT copies the runtime's accepted slot for automatic handoff; explicit NIL
requests no slot. Capture the choice and generation before the worker starts.
Configured operations must still own the active desired generation. If worker
creation or publication fails before the handoff completes, cancel and withdraw
only this operation and release its start gate so the worker exits without storage
work. No join occurs under the publication lock."
  (physical-follow-endpoint-check host port prefix)
  (unless (<= (length prefix) 30) (error "follow pin prefix exceeds 30 characters"))
  (let* ((source (when runtime (physical-follow-config-source (physical-follow-runtime-config runtime))))
         (requested (or profile
                        (when source
                          (physical-follow-source-profile source))))
         (public-slot (physical-follow-public-slot-copy
                       (if (eq slot :inherit)
                           (when runtime
                             (physical-follow-config-public-slot (physical-follow-runtime-config runtime)))
                           slot)))
         (captured-generation (or generation
                                  (if runtime (physical-follow-runtime-generation runtime)
                                      *physical-follow-desired*)))
         (ready nil) (success nil)
         (operation (make-physical-follow-operation
                     :host (copy-seq host) :port port :prefix (copy-seq prefix) :runtime runtime
                     :context (append (list :requested-slot public-slot :automatic-p (not (null runtime))
                                            :generation captured-generation :configured-p configured-p)
                                      (when requested (list :requested-profile requested))))))
    (call-with-physical-follow-worker-publication
     nil (lambda ()
           (physical-follow-require-generation captured-generation)
           (when (and runtime *physical-follow-manual-reservation*)
             (error 'physical-follow-controller-cancelled))
           (when configured-p (physical-follow-check-desired-active captured-generation))
           (when (or *physical-follow-operation* *physical-follow-controller-blocked-p*
                     *physical-follow-controller-stopping-p*)
             (error "native follow controller is busy or stopping"))
           (unwind-protect
                (progn
                  (setf (physical-follow-operation-thread operation)
                        (sb-thread:make-thread
                         (lambda ()
                           (loop until ready do (sleep 0.001))
                           (unless (physical-follow-operation-cancelled-p operation)
                             (physical-follow-operation-run operation)))
                         :name "native follow transition"))
                  (physical-follow-test-point :after-controller-worker-create)
                  (setf *physical-follow-operation* operation)
                  (physical-follow-test-point :after-controller-worker-publication)
                  (setf success t ready t))
             (unless success
               (setf (physical-follow-operation-cancelled-p operation) t)
               (when (eq *physical-follow-operation* operation)
                 (setf *physical-follow-operation* nil)))
             (setf ready t))))
    operation))

(defun physical-follow-controller-cancel-join ()
  "Cancel the operation socket and join its thread outside command, reload and
live-operation admission locks. A failed join fences recovery."
  (let ((operation nil) (client nil))
    (with-physical-follow-lock
      (setf operation *physical-follow-operation*)
      (when operation
        (setf (physical-follow-operation-cancelled-p operation) t
              client (physical-follow-operation-client operation))))
    (when client
      (ignore-errors (physical-client-stop client)))
    (when operation
      (join-recovery-worker (physical-follow-operation-thread operation)
                            "native follow transition" :fence-on-timeout-p t)))
  :stopped)
