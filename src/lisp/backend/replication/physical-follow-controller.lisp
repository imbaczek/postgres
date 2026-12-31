(in-package #:pg)

;;; Native follow transitions and asynchronous source retirement.
;;; Save preparation before remote proof and reconcile pending state before use.
;;; Cancel sockets and join operations outside command, reload and admission locks.

(defun physical-follow-controller-loop ()
  (loop until *physical-follow-controller-stopping-p*
        do (handler-case (when (eq :idle (physical-follow-controller-step))
                           (return-from physical-follow-controller-loop :idle))
             ((or error sb-ext:timeout) (condition)
               (physical-follow-controller-record-error :controller condition)))
           (sleep 0.2)))

(defun physical-follow-controller-start-worker (&key force)
  (check-physical-recovery-worker-start)
  (when (or force
            (and (probe-file (physical-follow-config-path))
                 (>= (length (physical-follow-read-config)) 5)))
    (when (shutdown-in-progress-p)
      (error 'physical-recovery-worker-shutdown :format-control "follow controller cannot start during shutdown"))
    (with-physical-follow-lock
      (unless (and *physical-follow-controller-worker*
                   (sb-thread:thread-alive-p *physical-follow-controller-worker*))
        (setf *physical-follow-controller-stopping-p* nil
              *physical-follow-controller-worker*
              (sb-thread:make-thread #'physical-follow-controller-loop :name "native follow controller")))))
  *physical-follow-controller-worker*)

(defun physical-follow-controller-stop-worker ()
  "Stop cleanup and transitions, cancel sockets and join their workers.
Call outside command, reload and live-operation admission locks."
  (physical-follow-desired-stop-worker)
  (let ((worker nil) (client nil))
    (with-physical-follow-lock
      (setf *physical-follow-controller-stopping-p* t
            *physical-follow-controller-blocked-p* t
            *physical-follow-controller-block-owner* sb-thread:*current-thread*
            worker *physical-follow-controller-worker*
            client *physical-follow-cleanup-client*))
    (when client
      (ignore-errors (physical-client-stop client)))
    (physical-follow-controller-cancel-join)
    (when worker
      (join-recovery-worker worker "native follow controller")
      (with-physical-follow-lock
        (when (eq worker *physical-follow-controller-worker*)
          (setf *physical-follow-controller-worker* nil)))))
  :stopped)

(defun physical-follow-controller-status ()
  (let* ((config (when (probe-file (physical-follow-config-path)) (physical-follow-read-config)))
         (state (and config (physical-follow-controller-state config))))
    (with-physical-follow-lock
      (list :phase (cond ((null config) :none)
                         ((physical-follow-cleanup-only-p config) :cleanup)
                         ((getf state :preparing) :preparing)
                         ((fifth config) (getf (fifth config) :phase))
                         (t :bootstrap))
            :enabled (and config (physical-follow-controller-enabled-p config))
            :transition-running (not (null *physical-follow-operation*))
            :last-error (gethash :transition *physical-follow-controller-errors*)
            :cleanup-count (length (getf state :cleanup))
            :cleanup-capacity +physical-follow-cleanup-capacity+
            :cleanup (loop for entry in (getf state :cleanup)
                           collect (list :kind (getf entry :kind) :host (getf entry :host)
                                         :port (getf entry :port) :pin (getf entry :pin)
                                         :last-error (gethash entry *physical-follow-controller-errors*)))))))

(defun physical-follow-controller-fence-receipt (runtime config decision)
  (sb-thread:with-mutex (*physical-follow-command-lock*)
    ;; Manual reservations use command -> follow ordering too. Keep the
    ;; reservation check and the receiver stop on the same side of that gate.
    (with-physical-follow-lock
      (when *physical-follow-manual-reservation*
        (return-from physical-follow-controller-fence-receipt nil)))
    (unless (and (eq runtime *physical-follow-runtime*)
                 (equal (physical-follow-effective-config config)
                        (physical-follow-effective-config (physical-follow-read-config))))
      (return-from physical-follow-controller-fence-receipt nil))
    (physical-follow-wait-for-policy runtime (getf decision :reason))))

(defun physical-follow-controller-step ()
  "Start an eligible automatic transition or retry one queued retirement.
An empty cleanup-only configuration stops the worker but remains on disk."
  (let ((config (with-live-operation
                  (check-recovery-available)
                  (when (probe-file (physical-follow-config-path)) (physical-follow-read-config))))
        (runtime nil) (busy nil) (blocked nil) (manual nil) (auto-error nil) (decision nil))
    (with-physical-follow-lock
      (setf runtime *physical-follow-runtime* busy *physical-follow-operation*
            blocked (or *physical-follow-controller-blocked-p* *physical-follow-controller-stopping-p*)
            auto-error *physical-follow-auto-error*
            manual *physical-follow-manual-reservation*))
    (cond
      ((or (null config) blocked busy) nil)
      ((and (physical-follow-cleanup-only-p config)
            (null (getf (physical-follow-controller-state config) :cleanup))) :idle)
      ((and (not manual) runtime (physical-follow-generation-current-p (physical-follow-runtime-generation runtime))
            (physical-follow-runtime-transition runtime)
            (not (physical-follow-receiver-stopped-p runtime))
            (eq :replay-only (getf (setf decision (physical-follow-launch-decision config)) :action)))
       (physical-follow-controller-fence-receipt
        runtime config decision))
      ((and (not manual) runtime (physical-follow-generation-current-p (physical-follow-runtime-generation runtime))
            (physical-follow-runtime-transition runtime)
            (or (not (physical-follow-receiver-stopped-p runtime))
                (eq :policy-refresh (first (physical-follow-runtime-transition runtime)))
                (let ((transition (physical-follow-runtime-transition runtime)))
                  (and (eq :waiting (first transition))
                       (getf (cddr transition) :retry-source))))
            (physical-follow-controller-enabled-p config)
            (not (equal (first auto-error) (physical-follow-effective-config config)))
            (<= *physical-follow-auto-retry-after* (get-internal-real-time)))
       (physical-follow-start-operation (second config) (third config) "follow" runtime))
      (t
       (let ((entry (physical-follow-controller-next-cleanup config)))
         (when entry
           (setf *physical-follow-cleanup-last* entry)
           (physical-follow-controller-cleanup entry)))))))
