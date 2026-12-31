;;;; Launch, monitor and quiesce the local receiver and replay threads.

(in-package #:pg)

(defun physical-follow-receiver-loop (runtime)
  "Receive until stopped or a transition is ready.
A live reload cannot replace this active loop frame; restart the receiver to
adopt changes to its reset logic."
  (loop with archive-only = (physical-follow-runtime-archive-only-p runtime)
        with first-attempt = t
        until (or (physical-follow-receiver-stopped-p runtime) (shutdown-in-progress-p))
        do (handler-case
               (let ((cursor (with-physical-follow-generation-operation
                               (physical-follow-require-runtime-generation runtime)
                               (check-recovery-available)
                               (if (and archive-only (not first-attempt))
                                   (physical-store-flushed-lsn *physical-receive-store*)
                                   (physical-store-reset-unflushed *physical-receive-store*)))))
                 (setf first-attempt nil)
                 (setf cursor (physical-follow-restore-before-streaming runtime cursor))
                 (when (physical-follow-receiver-stopped-p runtime)
                   (return-from physical-follow-receiver-loop :stopped))
                 (let ((result (unless archive-only (physical-follow-session runtime cursor))))
                   (when result
                     (physical-follow-publish-transition runtime result)
                     (return-from physical-follow-receiver-loop :switch))))
             (physical-follow-source-changed (condition)
               (physical-follow-publish-transition
                runtime (list :refresh (physical-follow-changed-timeline condition)))
               (return-from physical-follow-receiver-loop :refresh))
             (physical-follow-route-changed ()
               (physical-follow-publish-transition runtime '(:refresh-route))
               (return-from physical-follow-receiver-loop :refresh))
             (physical-client-stopped ()
               (return-from physical-follow-receiver-loop :stopped))
             ((or error sb-ext:timeout) (condition)
               (unless (physical-follow-generation-current-p (physical-follow-runtime-generation runtime))
                 (return-from physical-follow-receiver-loop :superseded))
               (let ((terminal (physical-follow-terminal-p condition)))
                 (when (or (not (physical-follow-receiver-stopped-p runtime))
                           (and terminal (not *physical-recovery-failed-p*)))
                   (physical-follow-note-error runtime condition terminal)))))
           (unless (physical-follow-receiver-stopped-p runtime)
             (sleep (if archive-only 1 0.2)))))

(defun physical-follow-replay-loop (runtime)
  (loop until (or (physical-follow-runtime-stopped-p runtime) (shutdown-in-progress-p))
        do (handler-case
               (when (and (not (sb-thread:with-mutex (*physical-replay-pause-lock*)
                                 (or *physical-replay-paused-p* *physical-resource-pause*)))
                          (physical-recovery-replay-pending-p))
                 (physical-recovery-replay))
             (error (condition)
               (physical-follow-note-error runtime condition t)))
           (sleep 0.05)))

(defun physical-follow-check-launch (config)
  "Admit a bootstrap or reconciled active binding; validate bound state under
reload exclusion and quiescence before workers can read it."
  (physical-follow-check-config config)
  (when (or (physical-follow-cleanup-only-p config)
            (getf (physical-follow-controller-state config) :preparing)
            (not (physical-follow-controller-enabled-p config)))
    (error "native follow configuration does not admit a receiver"))
  (when (fifth config)
    (unless (and (eq :active (getf (fifth config) :phase))
                 (recovery-in-progress-p) *physical-receive-store*
                 (zerop *live-operation-depth*))
      (error "bound follow launch requires active streaming recovery outside admission"))
    (sb-thread:with-mutex (*reload-run-lock*)
      (with-live-operation-quiescence
        (physical-follow-check-active-state
         *physical-receive-store* (physical-recovery-verify-base-state) config))))
  config)

(defun physical-follow-launch-workers (config receive-p &optional transition generation configured-p)
  "Publish replay and, when RECEIVE-P, receipt workers together under the fence.
The caller holds the command mutex outside admission and has validated CONFIG.
Configured receipt also requires an active desired generation at publication;
the accepted binding alone does not authorize a stale configured launch.
If worker creation or publication fails before the handoff completes, stop and
withdraw only this runtime and always release its workers' start gate; they exit
without storage work. No join occurs under these locks."
  (unless (and (zerop *live-operation-depth*)
               (sb-thread:holding-mutex-p *physical-follow-command-lock*))
    (error "follow worker launch requires command exclusion outside admission"))
  (call-with-physical-follow-worker-publication
   t (lambda ()
       (when receive-p
         (physical-follow-require-generation generation)
         (when configured-p (physical-follow-check-desired-active generation)))
       (when *physical-follow-runtime* (error "native physical follow already has a runtime; stop it first"))
       (let ((runtime (make-physical-follow-runtime :host (second config) :port (third config)
                                                    :pin (fourth config) :generation generation :config (copy-tree config)
                                                    :receiver-stopped-p (not receive-p) :transition transition
                                                    :archive-only-p (eq receive-p :archive-only)))
             (ready nil) (success nil))
         (unwind-protect
              (flet ((run (function)
                       (loop until ready do (sleep 0.01))
                       (unless (physical-follow-runtime-stopped-p runtime)
                         (funcall function runtime))))
                (when receive-p
                  (setf (physical-follow-runtime-receiver-thread runtime)
                        (sb-thread:make-thread (lambda () (run #'physical-follow-receiver-loop))
                                               :name "native physical WAL receiver"))
                  (physical-follow-test-point :after-follow-receiver-create))
                (setf (physical-follow-runtime-replay-thread runtime)
                      (sb-thread:make-thread (lambda () (run #'physical-follow-replay-loop))
                                             :name "native physical WAL replay"))
                (physical-follow-test-point :after-follow-worker-create)
                (setf *physical-follow-runtime* runtime)
                (physical-follow-test-point :after-follow-runtime-publication)
                (setf success t ready t)
                :started)
           (unless success
             (setf (physical-follow-runtime-stopped-p runtime) t)
             (when (eq *physical-follow-runtime* runtime)
               (setf *physical-follow-runtime* nil)))
           (setf ready t))))))

(defun physical-follow-launch-decision (config)
  "Choose receipt, refresh or replay only from the admitted local state.
A completed retained fork launches replay without contacting the source."
  (with-live-operation
    (let* ((policy (getf *physical-recovery-state* :timeline-policy))
           (store *physical-receive-store*)
           (binding (fifth config)))
      (sb-thread:with-mutex ((physical-store-mutex store))
        (let* ((history (physical-store-retained-history store))
               (local (physical-follow-policy-selection policy history)))
          (unless (eq :discover (getf local :action))
            (return-from physical-follow-launch-decision local))
          (when (and (getf policy :target) (null binding))
            (return-from physical-follow-launch-decision (list :action :refresh)))
          (when binding
            (let* ((source-history (physical-follow-anchor-check (getf binding :anchor)))
                   (route (physical-follow-policy-selection policy history source-history))
                   (timeline (physical-store-selected-timeline store))
                   (entry (find timeline source-history :key #'timeline-history-entry-timeline))
                   (fork (and entry (timeline-history-entry-end entry))))
              (unless (eq :attach (getf route :action))
                (return-from physical-follow-launch-decision (list :action :refresh)))
              (when (and (eql timeline (getf policy :target)) fork
                         (= fork (physical-store-flushed-lsn store)))
                (return-from physical-follow-launch-decision
                  (list :action :replay-only :reason :timeline-target-reached)))))
          (list :action :receive))))))

(defun physical-follow-launch (config &optional generation configured-p)
  "Launch an admitted bootstrap or active bound config with the command mutex held."
  (check-physical-recovery-worker-start)
  (physical-follow-check-launch config)
  (let ((decision (physical-follow-launch-decision config)))
    (if (eq :receive (getf decision :action))
        (physical-follow-launch-workers config t nil generation configured-p)
        (physical-follow-launch-workers
         config nil (if (eq :refresh (getf decision :action))
                        '(:policy-refresh)
                        (list :waiting (getf decision :reason))) generation))))

(defun physical-follow-check-receiver-stop-admission ()
  ;; With reload excluded, reject a closed or terminal admission gate before
  ;; publishing a stop that would make the receiver need to exit through it.
  (unless (sb-thread:holding-mutex-p *reload-run-lock*)
    (error "receiver stop admission check requires reload exclusion"))
  (unless (call-with-live-operation-lock
           (lambda () (and *live-operation-admission-open*
                           (not *live-operation-terminal-shutdown*))))
    (error "receiver quiescence requires open admission"))
  (values))

(defun physical-follow-quiesce-receiver ()
  "Stop and join receipt, preserving replay, pause state, config and runtime.
The lifecycle owner must first block the controller and cancel its operation
outside command, reload and admission locks, then hold the command mutex here.
A controller operation already owns its transition when quiescing its runtime.
Hold reload exclusion with admission open through client stop, receiver join,
exit flush and checks, so reload cannot close admission while the receiver exits.
Mark receipt stopped under the generation fence; stop and join outside that
fence and admission. A failed join or exit flush signals an error."
  (when (plusp *live-operation-depth*)
    (error "receiver quiescence must join outside admission"))
  (unless (sb-thread:holding-mutex-p *physical-follow-command-lock*)
    (error "receiver quiescence requires follow command exclusion"))
  (flet ((stop-receipt ()
           (let ((runtime *physical-follow-runtime*))
             (when runtime
               (physical-follow-check-receiver-stop-admission)
               (let ((client (call-with-physical-follow-generation-fence
                              (lambda ()
                                (with-physical-follow-lock
                                  (setf (physical-follow-runtime-receiver-stopped-p runtime) t
                                        (physical-follow-runtime-transition runtime) nil)
                                  (physical-follow-runtime-client runtime))))))
                 (when client (ignore-errors (physical-client-stop client))))
               (let ((thread (physical-follow-runtime-receiver-thread runtime)))
                 (when thread (join-recovery-worker thread "native physical receiver")))
               (physical-follow-flush-on-exit runtime)
               (physical-follow-check-exit)
               (physical-follow-monitor-stop runtime)))
           :stopped))
    (if (sb-thread:holding-mutex-p *reload-run-lock*)
        (stop-receipt)
        (sb-thread:with-mutex (*reload-run-lock*)
          (stop-receipt)))))

(defun physical-follow-quiesce-runtime ()
  "Stop and join both workers and preserve durable follow configuration.
The caller owns the command mutex and joins outside admission. A lifecycle
owner first blocks and cancels the controller; a controller operation already
owns its transition. Publish stop and retirement under the generation fence;
join workers outside it. An existing reload owner must have open admission
before publishing stop. Receiver quiescence releases reload exclusion it
acquired before the replay join. Caller-owned exclusion stays with the caller;
replay and restartpoint work can need that lock."
  (when (plusp *live-operation-depth*) (error "follow quiescence must join outside admission"))
  (let ((runtime *physical-follow-runtime*))
    (when runtime
      (when (sb-thread:holding-mutex-p *reload-run-lock*)
        (physical-follow-check-receiver-stop-admission))
      (call-with-physical-follow-generation-fence
       (lambda ()
         (with-physical-follow-lock
           (setf (physical-follow-runtime-stopped-p runtime) t))))
      (physical-follow-quiesce-receiver)
      (let ((thread (physical-follow-runtime-replay-thread runtime)))
        (when thread (join-recovery-worker thread "native physical replay worker")))
      (call-with-physical-follow-generation-fence
       (lambda ()
         (with-physical-follow-lock
           (setf *physical-follow-runtime* nil))))))
  :stopped)
