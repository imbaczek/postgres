(in-package #:pg)

;;; Reconcile configured source settings without choosing a writer.
;;; Stop old receipt before replacement; retain replay, proof and cleanup debt.
;;; Join workers outside admission and lifecycle locks. Final publication checks
;;; decide whether an asynchronous attempt still owns receipt authority.

(defun physical-follow-call-with-controller-blocked (function)
  "Block new transitions, cancel and join the current operation, then run FUNCTION.
The caller must not hold command, reload or live-operation admission locks."
  (physical-follow-call-with-desired-paused
   (lambda ()
     (let ((nested nil))
       (with-physical-follow-lock
         (cond ((eq *physical-follow-controller-block-owner* sb-thread:*current-thread*)
                (setf nested t))
               (*physical-follow-controller-blocked-p* (error "native follow lifecycle operation is already active"))
               (t (setf *physical-follow-controller-blocked-p* t
                        *physical-follow-controller-block-owner* sb-thread:*current-thread*))))
       (if nested (funcall function)
           (unwind-protect
                (progn (physical-follow-controller-cancel-join) (funcall function))
             (with-physical-follow-lock
               (unless *physical-follow-controller-stopping-p*
                 (setf *physical-follow-controller-blocked-p* nil
                       *physical-follow-controller-block-owner* nil)))))))))

(defun physical-follow-disable-desired-receipt (desired)
  "Disable old receipt before a configured replacement or an empty conninfo.
Keep replay and its pause state, and queue unfinished preparation for cleanup.
Persist the disabled state under reload exclusion, live-operation quiescence
and the generation fence. Receiver stop and join precede fenced publication."
  (physical-follow-call-with-controller-blocked
   (lambda ()
     (sb-thread:with-mutex (*physical-follow-command-lock*)
       (physical-follow-check-desired-active desired)
       (check-physical-recovery-worker-start)
       (let* ((runtime *physical-follow-runtime*)
              (keep-archive
                (and runtime (physical-follow-runtime-archive-only-p runtime)
                     (not (physical-follow-receiver-stopped-p runtime))
                     (eq desired (physical-follow-runtime-generation runtime))))
              (disabled nil))
         (unless keep-archive
           (physical-follow-quiesce-receiver))
         (sb-thread:with-mutex (*reload-run-lock*)
           (with-live-operation-quiescence
             (physical-follow-check-desired-active desired)
             (check-physical-recovery-worker-start)
             (let* ((base (physical-recovery-verify-base-state))
                    (current (physical-follow-read-config))
                    (remembered (physical-follow-with-controller
                                 current (physical-follow-remember-config-timeline current)))
                    (settled (physical-follow-abandon-preparation-config remembered))
                    (state (physical-follow-controller-state settled)))
               (physical-follow-controller-check-current current)
               (setf (getf state :enabled) nil
                     disabled (physical-follow-with-controller settled state))
               (physical-follow-config-image disabled)
               (with-physical-follow-controller-publication (obsolete)
                 (physical-follow-check-desired-active desired)
                 (check-physical-recovery-worker-start)
                 (physical-follow-persist-management base)
                 (unless (equal disabled current)
                   (physical-follow-controller-save-config disabled))
                 (with-physical-follow-lock
                   (when *physical-follow-runtime*
                     (setf (physical-follow-runtime-config *physical-follow-runtime*) (copy-tree disabled))))))))
         (when (and *physical-follow-runtime* (not keep-archive)
                    (physical-follow-archive-receipt-enabled-p disabled))
           (physical-follow-quiesce-runtime))
         (unless *physical-follow-runtime*
           (physical-follow-check-desired-active desired)
           (physical-follow-launch-replay-only disabled desired t))
         disabled)))))

(defun physical-follow-mark-desired-applied (desired)
  (with-physical-follow-lock
    (physical-follow-check-desired-active desired)
    (setf *physical-follow-desired-applied* desired
          *physical-follow-desired-last-error* nil))
  :applied)

(defun physical-follow-reconcile-desired-step ()
  "Reconcile one claimed generation, retrying failures without restoring old receipt.
An empty conninfo allows replay and configured archive receipt. A superseded
attempt cannot publish new attachment authority, current-generation error status
or the applied marker; cleanup of its exact saved preparation remains allowed.
The join is outside the generation fence. The native source must support this
controller's preparation and cleanup protocol; this worker does not provide
an external failover coordinator."
  (let ((desired (with-physical-follow-lock *physical-follow-desired*)))
    (cond
      ((not (physical-follow-desired-claimed-p desired)) :unmanaged)
      ((or *physical-follow-desired-stopping-p* (shutdown-in-progress-p)) :shutdown)
      ((eq desired *physical-follow-manual-generation*) :suspended)
      ((eq desired *physical-follow-desired-applied*) :applied)
      ((not (recovery-in-progress-p)) :inactive)
      (t
       (handler-case
           (progn
             (when (eq :deferred (physical-follow-ensure-attachment-state))
               (return-from physical-follow-reconcile-desired-step :retry))
             (physical-follow-disable-desired-receipt desired)
             (when (zerop (length (%physical-follow-desired-conninfo desired)))
               (return-from physical-follow-reconcile-desired-step
                 (physical-follow-mark-desired-applied desired)))
             (let* ((profile (make-physical-libpq-profile
                              (physical-follow-desired-receiver-conninfo desired)
                              :fallback (physical-follow-desired-fallback desired) :mode :physical))
                    (operation (physical-follow-start-operation
                                "libpq" 5432 "configured" nil profile
                                (physical-follow-desired-slot desired) desired t)))
               (sb-thread:join-thread (physical-follow-operation-thread operation))
               (physical-follow-check-desired-active desired)
               (cond
                 ((or *physical-recovery-failed-p* (physical-follow-operation-error operation)) :retry)
                 ((or (eq :started (physical-follow-operation-result operation))
                      (eq :replay-only
                          (getf (getf (physical-follow-operation-context operation) :local-decision) :action)))
                  (physical-follow-mark-desired-applied desired))
                 (t :retry))))
         (physical-follow-generation-changed () :superseded)
         (physical-recovery-worker-shutdown () :shutdown)
         ((or error sb-ext:timeout) (condition)
           (let ((message (princ-to-string condition)))
             (with-physical-follow-lock
               (when (handler-case (physical-follow-check-desired-active desired)
                       (physical-follow-generation-changed () nil))
                 (setf *physical-follow-desired-last-error* message))))
           (if *physical-recovery-failed-p* :failed :retry)))))))

(defun physical-follow-desired-loop ()
  (let ((last nil) (retry-after 0))
    (loop
      (when (or *physical-follow-desired-stopping-p* (shutdown-in-progress-p)
                *physical-recovery-failed-p* (not (recovery-in-progress-p)))
        (return))
      (let ((desired *physical-follow-desired*) (now (get-internal-real-time)))
        (unless (eq desired last) (setf last desired retry-after 0))
        (when (>= now retry-after)
          (let ((result (physical-follow-reconcile-desired-step)))
            (when (eq result :failed) (return))
            (setf retry-after (+ (get-internal-real-time) internal-time-units-per-second))))
        (sb-thread:wait-on-semaphore *physical-follow-desired-wake* :timeout 0.2)))))

(defun physical-follow-desired-start-worker (&key (reset-applied-p t))
  (unless (and *postmaster-data-lock* (postmaster-pid-owned-p)
               (recovery-in-progress-p)
               (member (getf *physical-recovery-state* :phase) '(1 2)))
    (return-from physical-follow-desired-start-worker :inactive))
  (check-physical-recovery-worker-start)
  (with-physical-follow-lock
    (unless (and *physical-follow-desired-worker*
                 (sb-thread:thread-alive-p *physical-follow-desired-worker*))
      (let ((ready nil))
        (when reset-applied-p (setf *physical-follow-desired-applied* nil))
        (setf *physical-follow-desired-stopping-p* nil
              *physical-follow-desired-worker*
              (sb-thread:make-thread
               (lambda ()
                 (loop until ready do (sleep 0.001))
                 (physical-follow-desired-loop))
               :name "configured native follow")
              ready t))))
  :started)

(defun physical-follow-desired-stop-worker ()
  "Stop the configured worker and cancel its operation before joining it.
Join outside the follow lock; failure to stop marks recovery failed."
  (let ((worker nil) (client nil))
    (with-physical-follow-lock
      (setf *physical-follow-desired-stopping-p* t
            worker *physical-follow-desired-worker*)
      (let ((operation *physical-follow-operation*))
        (when (and operation (getf (physical-follow-operation-context operation) :configured-p))
          (setf (physical-follow-operation-cancelled-p operation) t
                client (physical-follow-operation-client operation)))))
    (sb-thread:signal-semaphore *physical-follow-desired-wake*)
    (when client (ignore-errors (physical-client-stop client)))
    (when worker
      (join-recovery-worker worker "configured follow worker" :timeout 30 :fence-on-timeout-p t)
      (with-physical-follow-lock
        (when (eq worker *physical-follow-desired-worker*)
          (setf *physical-follow-desired-worker* nil))))
    (not (null worker))))

(defun physical-follow-restart-desired-worker-p ()
  (and (recovery-in-progress-p)
       (member (getf *physical-recovery-state* :phase) '(1 2))
       (not *physical-recovery-failed-p*) (not *physical-shutdown-state*)
       (not *physical-promotion-stopping-p*) (not (shutdown-in-progress-p))))

(defun physical-follow-call-with-desired-paused (function)
  "Temporarily stop the configured worker for a lifecycle operation.
Restart it when recovery still permits work; join outside live admission."
  (when (plusp *live-operation-depth*)
    (error "configured follow must be joined outside operation admission"))
  (let ((paused (when (and *physical-follow-desired-worker*
                           (not (eq *physical-follow-desired-worker* sb-thread:*current-thread*)))
                  (physical-follow-desired-stop-worker))))
    (unwind-protect (funcall function)
      (when (and paused (physical-follow-restart-desired-worker-p))
        (physical-follow-desired-start-worker)))))

(defun physical-follow-call-with-manual-source (function)
  "Reserve a manual source operation and suspend its successful generation.
Take command then follow lock for reservation, releasing both before joining.
A later desired generation can resume configured reconciliation."
  (when (getf *physical-recovery-state* :archive-plan)
    (error "cannot change the source of targeted archive recovery"))
  (when (plusp *live-operation-depth*)
    (error "manual follow requires its own operation admission"))
  (when (sb-thread:holding-mutex-p *physical-follow-command-lock*)
    (error "manual follow must reserve outside command exclusion"))
  (let ((resume-p nil) (generation nil)
                       (reservation (list sb-thread:*current-thread*)))
    ;; Reserve before joining the manager so a competing command cannot
    ;; consume the interval in which the worker pointer is cleared.
    (sb-thread:with-mutex (*physical-follow-command-lock*)
      (with-physical-follow-lock
        (when *physical-follow-manual-reservation*
          (error "another manual follow command is active"))
        (setf *physical-follow-manual-reservation* reservation
              generation *physical-follow-desired*
              resume-p (not (null *physical-follow-desired-worker*)))))
    (unwind-protect
         (progn
           (when resume-p (physical-follow-desired-stop-worker))
           (let ((result (funcall function generation)))
             (when (member result '(:started :stopped))
               (with-physical-follow-lock
                 (physical-follow-require-generation generation)
                 (when (physical-follow-desired-claimed-p generation)
                   (setf *physical-follow-manual-generation* generation))))
             result))
      (with-physical-follow-lock
        (when (eq reservation *physical-follow-manual-reservation*)
          (setf *physical-follow-manual-reservation* nil)))
      (when (and resume-p (physical-follow-restart-desired-worker-p))
        (physical-follow-desired-start-worker :reset-applied-p nil)))))
