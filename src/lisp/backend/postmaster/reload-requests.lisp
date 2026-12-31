;;;; Record reload requests and serialize configuration work with definition changes.

(in-package #:pg)

;; The process's real stdout/stderr, captured at startup so that a reload
;; triggered from a REPL connection can send ASDF's chatter to the server log
;; instead of the client.
(defvar *server-output* nil)
(defvar *server-error* nil)

(defun capture-server-streams ()
  (setf *server-output* *standard-output*
        *server-error* *error-output*))

;; Serialize SIGHUP reloads and explicit (reload) calls so they cannot run
;; concurrently and interleave a half-compiled image.
(defvar *reload-run-lock* (sb-thread:make-mutex :name "pg reload run lock")
  "Serialize code reload drain and compilation.")

(defvar *reload-definition-lock* (sb-thread:make-mutex :name "pg reload definitions")
  "Serialize configuration preparation and commit with definition replacement.")

(defvar *reload-configuration-worker* nil)

(defvar *reload-code-worker* nil)

(defvar *reload-worker-wake* (sb-thread:make-semaphore :count 0))

(defvar *reload-worker-join-timeout* 5
  "Bound each worker join in seconds, not time spent waiting for mutexes.")

(defvar *reload-service-failure* nil
  "First unexpected worker condition, or :ABNORMAL-EXIT for a nonlocal exit.
NIL until a worker exits abnormally.")

(defun call-with-reload-definitions (function)
  "Serialize configuration work with definition replacement.
A symbol FUNCTION is resolved while the lock is held, after any code reload."
  (if (sb-thread:holding-mutex-p *reload-definition-lock*)
      (funcall function)
      (sb-thread:with-mutex (*reload-definition-lock*)
        (funcall function))))

(defconstant +reload-request-configuration+ 1)

(defconstant +reload-request-code+ 2)

(defconstant +reload-service-stopped+ 4)

(defvar *reload-requests* 0
  "Pending configuration and code bits, or terminal STOPPED.
Repeated requests share bits; pending bits survive ASDF reload.")

(define-condition reload-service-stopped (error) ())

(defun reload-service-stopped-p ()
  (logtest +reload-service-stopped+ *reload-requests*))

(defun check-reload-service-running ()
  (when (reload-service-stopped-p) (error 'reload-service-stopped))
  (values))

(defun reload-request-p (mask)
  (logtest mask *reload-requests*))

(defun request-reload-bits (mask)
  "Add request bits atomically unless the service is stopped.
Concurrent requests remain pending for their consumers."
  (loop for old = *reload-requests*
        for new = (logior old mask)
        when (logtest +reload-service-stopped+ old) return nil
          when (eql old (sb-ext:compare-and-swap *reload-requests* old new))
            return t))

(defun claim-reload-request (mask)
  "Claim only MASK, preserving other bits and requests arriving during work."
  (loop for old = *reload-requests*
        for new = (logandc2 old mask)
        unless (and (not (logtest +reload-service-stopped+ old)) (logtest mask old))
          return nil
        when (eql old (sb-ext:compare-and-swap *reload-requests* old new))
          return t))

(defun request-configuration-reload ()
  "Queue a configuration reload without taking a lock or draining code owners."
  (request-reload-bits +reload-request-configuration+))

(defun handle-configuration-reload-signal (signum info context)
  "Queue a SIGVTALRM configuration reload without touching code owners.
SBCL reserves SIGUSR2 for stop-the-world GC.  Neither this server nor the
pinned SBCL runtime arms ITIMER_VIRTUAL, which would also emit SIGVTALRM."
  (declare (ignore signum info context))
  (request-configuration-reload))

(defun request-reload (&rest signal-info)
  "Record configuration and code requests without taking a lock."
  (declare (ignore signal-info))
  (request-reload-bits (logior +reload-request-configuration+ +reload-request-code+)))
