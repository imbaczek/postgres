;;;; Backend wait reporting, statement deadlines and interrupt delivery.

(in-package #:pg)

(defmacro with-backend-wait-state ((backend accessor value) &body body)
  "Publish BACKEND's wait state for BODY and restore the previous value on exit.
The backend thread writes one slot. Readers may sample it without waiting on
the lock that the backend is trying to acquire."
  (let ((backend-value (gensym "BACKEND-"))
        (wait-value (gensym "WAIT-VALUE-"))
        (previous (gensym "PREVIOUS-")))
    `(let* ((,backend-value ,backend)
            (,wait-value ,value)
            (,previous (when ,backend-value (,accessor ,backend-value))))
       (unwind-protect
            (progn
              (when ,backend-value
                (setf (,accessor ,backend-value) ,wait-value))
              ,@body)
         (when ,backend-value
           (setf (,accessor ,backend-value) ,previous))))))

(defmacro with-backend-client-read-wait (&body body)
  "Mark frontend input waits for the current backend."
  `(with-backend-wait-state (*backend* backend-activity-wait-event :client-read)
     ,@body))

(defmacro with-backend-client-write-wait ((stream) &body body)
  "Mark frontend I/O while omitting buffered or discarded SQL destinations."
  (let ((destination (gensym "DESTINATION-")))
    `(let ((,destination ,stream))
       (with-backend-wait-state
           ((and *backend* (eq ,destination (backend-stream *backend*)) *backend*)
            backend-activity-wait-event :client-write)
         ,@body))))

(defun call-with-backend-io-wait (event function)
  "Expose I/O while executing FUNCTION under its existing storage ownership."
  (declare (dynamic-extent function))
  (with-backend-wait-state (*backend* backend-activity-wait-event event)
    (funcall function)))

(defun clear-statement-timeout (&optional (backend *backend*))
  (when backend (setf (backend-statement-deadline backend) nil)))

(defun arm-statement-timeout (&optional (backend *backend*))
  "Arm once after admission; parsing and the first statement share one deadline."
  (when (and backend (not (backend-statement-deadline backend)))
    (let ((milliseconds (gethash "statement_timeout" (backend-settings backend) 0)))
      (when (plusp milliseconds)
        (setf (backend-statement-deadline backend)
              (+ (get-internal-real-time)
                 (ceiling (* milliseconds internal-time-units-per-second) 1000)))))))

(defun backend-wait-timeout ()
  "Bound cooperative waits by the statement deadline, with a short cancel poll."
  (let ((deadline (and *backend* (backend-statement-deadline *backend*))))
    (if deadline
        (max 0.001 (min 0.1 (/ (- deadline (get-internal-real-time))
                               (float internal-time-units-per-second 1d0))))
        0.1)))

(defun condition-wait-with-timeout (waitqueue mutex &optional deadline)
  "Wait with bounded interrupt latency, returning with MUTEX held after timeout."
  (let* ((timeout (backend-wait-timeout))
         (notified
           (sb-thread:condition-wait
            waitqueue mutex :timeout
            (if deadline
                (min timeout (max 0.001d0 (/ (- deadline (get-internal-real-time))
                                             (float internal-time-units-per-second 1d0))))
                timeout))))
    ;; SBCL returns NIL on timeout without reacquiring MUTEX.
    (unless notified
      (sb-thread:grab-mutex mutex))
    notified))

(defun note-backend-wal-failure (condition)
  "Retain the first WAL failure for this backend until it terminates."
  (when (and *backend* (not (backend-wal-failure *backend*)))
    (setf (backend-wal-failure *backend*) condition))
  (values))

(defun current-backend-wal-failed-p ()
  "Return true if this backend has latched a WAL failure."
  (and *backend* (not (null (backend-wal-failure *backend*)))))

(defvar *physical-slot-cold-cleanup-owner* nil
  "First backend requiring cold slot reconciliation. Set under the WAL mutex
and observed by admission without taking the WAL mutex.")

(defun check-backend-frontend-output ()
  "End the backend before reading another request when output is suppressed."
  (when (and *backend* (backend-frontend-output-suppressed-reason *backend*))
    (ereport-fatal "08006" "connection closed after unconfirmed synchronous commit"))
  (values))

(defvar *exiting-backend* nil
  "The backend whose session this thread is retiring. Like proc_exit_inprogress
in C, this defers termination during cleanup. Waiters still receive wakeups.")

(defun deliver-backend-termination (backend)
  ;; Consume only at delivery, and let termination supersede query cancel.
  ;; A queued helper becomes a no-op if a cooperative check delivered it first.
  ;; A failed backend keeps its original WAL error; other backends still terminate.
  ;; Likewise, let the cold-cleanup owner deliver its error before process exit.
  (when (and backend (backend-termination-pending backend)
             (not (eq backend *exiting-backend*))
             (not (backend-wal-failure backend))
             (not (eq backend *physical-slot-cold-cleanup-owner*)))
    (let ((reason (backend-termination-pending backend)))
      (setf (backend-termination-pending backend) nil
            (backend-cancel-pending backend) nil)
      (if (eq reason :database-dropped)
          (ereport-fatal "57P04" "terminating connection due to conflict with recovery"
                         :detail "User was connected to a database that must be dropped.")
          (ereport-fatal "57P01" "terminating connection due to administrator command"))))
  (values))

(defun check-for-interrupts ()
  "Deliver pending termination before checking statement timeout or cancel.
After a WAL failure, leave pending interrupts alone so they cannot replace it."
  (let ((backend *backend*))
    (unless backend
      (return-from check-for-interrupts nil))
    (when (or (backend-wal-failure backend)
              (eq backend *physical-slot-cold-cleanup-owner*))
      (return-from check-for-interrupts (values)))
    (when (backend-frontend-output-suppressed-reason backend)
      (check-backend-frontend-output))
    (when (backend-termination-pending backend)
      (deliver-backend-termination backend))
    (let ((deadline (backend-statement-deadline backend)))
      (when (and deadline (>= (get-internal-real-time) deadline))
        (clear-statement-timeout)
        (setf (backend-cancel-pending backend) nil)
        (ereport "57014" "canceling statement due to statement timeout")))
    (when (backend-cancel-pending backend)
      (setf (backend-cancel-pending backend) nil)
      (ereport "57014" "canceling statement due to user request"))))
