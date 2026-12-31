;;;; Drain executable owners for a code reload and service configuration requests separately.

(in-package #:pg)

(defun try-call-with-live-operation-reload (function)
  ;; Check both censuses while admission is closed. Return the parked
  ;; generation and executable owners so the caller can reopen before waiting.
  (sb-thread:with-mutex (*reload-run-lock*)
    (with-live-operation-quiescence
      (let ((generation
              (call-with-live-operation-lock
               (lambda ()
                 (when (plusp (hash-table-count *live-operation-parked*))
                   *live-operation-park-generation*)))))
        (let ((owners (query-execution-owner-reload-state t)))
          (if (or owners generation)
              (values nil nil generation owners)
              (values t (multiple-value-list (funcall function)) nil nil)))))))

(defun call-with-live-operation-reload (function)
  "Run FUNCTION after active, parked, and suspended query owners have drained.

Reopen admission and release the reload lock before waiting, so a client can
resume or close a portal that retains executable state. Definition exclusion is
taken by the code caller only after the active, parked and query-owner drains."
  (when (or (plusp *live-operation-depth*) *live-operation-parked-p*
            (query-execution-owner-thread-retains-state-p))
    (error "reload exclusion requires an outside caller"))
  (loop
    (when *live-operation-drain-cancel-check*
      (funcall *live-operation-drain-cancel-check*))
    (multiple-value-bind (finished values generation owners)
        (try-call-with-live-operation-reload function)
      (when finished (return (values-list values)))
      (if owners
          (wait-for-query-execution-owners owners *live-operation-drain-cancel-check*)
          (call-with-live-operation-lock
           (lambda ()
             (loop while (and (= generation *live-operation-park-generation*)
                              (plusp (hash-table-count *live-operation-parked*)))
                   do (wait-for-reload-condition *live-operation-cv* *live-operation-lock*
                                                 *live-operation-drain-cancel-check*))))))))

(defun configuration-reload-attempt-under-definition-lock ()
  (startup-reload-settings-under-definition-lock)
  t)

(defun configuration-reload-step ()
  "Prepare and commit configuration under definition exclusion, without admission.
On a stale predecessor, release exclusion and retry from fresh inputs; log other
invalid candidates once. This path does not take the code reload lock."
  (loop
    (handler-case
        (return (call-with-reload-definitions 'configuration-reload-attempt-under-definition-lock))
      ((or startup-configuration-changed physical-follow-generation-changed) ()
        (when (reload-service-stopped-p) (return nil))
        (sleep 0.01))
      (reload-service-stopped () (return nil))
      (error (condition)
        (admin-log "configuration reload failed: ~a" condition)
        (return nil)))))

(defun reload-code-under-definition-lock ()
  "Check the service again before ASDF replaces definitions under exclusion."
  (check-reload-service-running)
  (let ((*standard-output* (or *server-output* *standard-output*))
        (*error-output* (or *server-error* *error-output*))
        (*compile-verbose* nil) (*load-verbose* nil))
    ;; Reinstall the SQL types dependency inside the same definition exclusion.
    (asdf:load-system "pg" :force '("pg" "pg/sql-types"))
    (startup-reload-settings-under-definition-lock)
    t))

(defun execute-code-reload ()
  "Drain executable owners before taking definition exclusion for code reload."
  (when (reload-service-stopped-p) (return-from execute-code-reload nil))
  (format t "~&pg-lisp: reloading code...~%")
  (finish-output)
  (let ((ok
          (handler-case
              (let ((*live-operation-drain-cancel-check* #'check-reload-service-running))
                (call-with-live-operation-reload
                 (lambda ()
                   (call-with-reload-definitions 'reload-code-under-definition-lock))))
            ((or startup-configuration-changed physical-follow-generation-changed) ()
              (configuration-reload-step))
            (reload-service-stopped () nil)
            (error (condition)
              (format *error-output* "~&pg-lisp: reload failed: ~a~%" condition)
              (finish-output *error-output*)
              nil))))
    (format t "~&pg-lisp: reload ~:[failed (see server log)~;complete~]~%" ok)
    (finish-output)
    ok))

(defun reload ()
  "Request configuration first, then reload code or queue both requests.
A caller retaining admission or executable state must queue both requests."
  (when (or (plusp *live-operation-depth*) *live-operation-parked-p*
            (query-execution-owner-thread-retains-state-p))
    (request-reload)
    (return-from reload :queued))
  (request-configuration-reload)
  (if (reload-service-stopped-p) nil (execute-code-reload)))

(defun publish-reload-service-stop ()
  "Publish STOPPED under definition then generation exclusion."
  (unless (sb-thread:holding-mutex-p *reload-definition-lock*)
    (error "reload stop publication requires definition exclusion"))
  (call-with-physical-follow-generation-publication
   (lambda () (setf *reload-requests* +reload-service-stopped+))
   (constantly nil)))

(defun fail-reload-service (condition)
  "Keep the first worker failure, stop the service, and wake both workers.
Publish stop under the locks; wake the peer after releasing them."
  (sb-sys:without-interrupts
    (sb-ext:compare-and-swap *reload-service-failure* nil condition)
    (call-with-reload-definitions 'publish-reload-service-stop)
    (dotimes (index 2) (sb-thread:signal-semaphore *reload-worker-wake*)))
  (values))

(defun reload-worker-loop (kind ready)
  "Consume KIND's requests until stopped, fencing abnormal exits.
The outer interrupt mask protects failure cleanup; a failed service is not
restarted automatically."
  (let ((normal nil) (failure nil))
    (sb-sys:without-interrupts
      (unwind-protect
           (sb-sys:allow-with-interrupts
             (sb-sys:with-local-interrupts
               (handler-case
                   (progn
                     (when ready (sb-thread:wait-on-semaphore ready))
                     (let ((mask (ecase kind
                                   (:configuration +reload-request-configuration+)
                                   (:code +reload-request-code+))))
                       (loop until (reload-service-stopped-p)
                             do (if (claim-reload-request mask)
                                    (ecase kind
                                      (:configuration (configuration-reload-step))
                                      (:code (execute-code-reload)))
                                    (sb-thread:wait-on-semaphore *reload-worker-wake* :timeout 0.05))))
                     (setf normal t))
                 (error (condition) (setf failure condition))
                 (sb-ext:timeout (condition) (setf failure condition)))))
        (unless normal (fail-reload-service (or failure :abnormal-exit))))))
  (values))

(defun reload-loop ()
  (reload-worker-loop :code nil))

(defun start-reload-workers ()
  "Start the two tracked workers behind a shared ready gate.
A complete live pair makes this idempotent. On partial start, publish STOPPED
while definition exclusion is held and release both children. Otherwise pending
requests remain intact."
  (call-with-reload-definitions
   (lambda ()
     (check-reload-service-running)
     (when (or *reload-configuration-worker* *reload-code-worker*)
       (unless (and *reload-configuration-worker* *reload-code-worker*
                    (sb-thread:thread-alive-p *reload-configuration-worker*)
                    (sb-thread:thread-alive-p *reload-code-worker*))
         (error "reload service has an incomplete worker set"))
       (return-from start-reload-workers (values)))
     (let ((ready (sb-thread:make-semaphore :count 0)) (published nil))
       (sb-sys:without-interrupts
         (unwind-protect
              (progn
                (setf *reload-configuration-worker*
                      (sb-thread:make-thread
                       (lambda () (reload-worker-loop :configuration ready))
                       :name "pg configuration reloader"))
                (setf *reload-code-worker*
                      (sb-thread:make-thread
                       (lambda () (reload-worker-loop :code ready))
                       :name "pg code reloader"))
                (setf published t))
           ;; Definition exclusion is held and both children are still gated.
           (unless published (setf *reload-requests* +reload-service-stopped+))
           (dotimes (index 2) (sb-thread:signal-semaphore ready)))))))
  (values))

(defun stop-reload-workers ()
  "Stop and join reload workers before storage finalization.
Join outside the locks with a bounded wait; a timeout prevents finalization."
  (when (or (plusp *live-operation-depth*)
            (sb-thread:holding-mutex-p *reload-definition-lock*)
            (sb-thread:holding-mutex-p *reload-run-lock*)
            (sb-thread:holding-mutex-p *live-operation-lock*))
    (error "reload service stop requires an outside caller"))
  (let ((threads nil))
    (sb-sys:without-interrupts
      (call-with-reload-definitions
       (lambda ()
         (setf threads (remove nil (list *reload-configuration-worker* *reload-code-worker*)))
         (when (member sb-thread:*current-thread* threads :test #'eq)
           (error "reload workers cannot join themselves"))
         (publish-reload-service-stop)))
      (dotimes (index 2) (sb-thread:signal-semaphore *reload-worker-wake*))
      (dolist (thread threads)
        (sb-sys:allow-with-interrupts
          (sb-sys:with-local-interrupts
            (sb-thread:join-thread thread :timeout *reload-worker-join-timeout* :default :timed-out)))
        (when (sb-thread:thread-alive-p thread)
          (error "reload worker failed to stop before storage finalization")))))
  (values))

(defun enable-reload ()
  "Install code and configuration signals and start their workers."
  (start-reload-workers)
  (sb-sys:enable-interrupt sb-unix:sighup #'request-reload)
  (sb-sys:enable-interrupt sb-unix:sigvtalrm #'handle-configuration-reload-signal)
  (values))
