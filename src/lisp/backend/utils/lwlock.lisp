;;;; lwlock.lisp -- coarse locks for the MVP.

(in-package #:pg)

(defvar *write-lock* (sb-thread:make-mutex :name "pg write lock"))
(defvar *catalog-lock* (sb-thread:make-mutex :name "pg catalog lock"))
(defvar *buffer-lock* (sb-thread:make-mutex :name "pg buffer lock"))

(defconstant +mutex-spin-limit+ 64)

(defvar *backend-mutex-spins* nil
  "Per-session wait budget. Only frontend dispatch binds it to a count.")

(defun wait-for-brief-mutex-release (mutex)
  "Adapt like PostgreSQL's finish_spin_delay. A quick release restores the
budget, while a preempted owner or a single shared CPU makes it shrink."
  (loop repeat *backend-mutex-spins*
        do (sb-ext:spin-loop-hint)
           (unless (sb-thread:mutex-owner mutex)
             (setf *backend-mutex-spins* +mutex-spin-limit+)
             (return))
        finally (setf *backend-mutex-spins* (max 1 (- *backend-mutex-spins* 4)))))

(declaim (inline briefly-wait-for-mutex))

(defun briefly-wait-for-mutex (mutex)
  "Give a short critical section time to finish before entering a kernel wait.
Immediate blocking can cost more than the protected work. The owner is
only a hint. Callers still acquire the mutex normally."
  (when (and *backend-mutex-spins* (sb-thread:mutex-owner mutex))
    (wait-for-brief-mutex-release mutex))
  mutex)

(defvar *catalog-read-token* nil
  "Weak catalog identity shared by prepared scans until the next potential edit.")

(defmacro with-catalog-read-lock (&body body)
  "Inspect the catalog under writer exclusion without invalidating prior reads.
Only use for operations that cannot edit shared descriptors."
  `(sb-thread:with-mutex ((briefly-wait-for-mutex *write-lock*)) ,@body))

(defmacro with-write-lock (&body body)
  "Revoke saved dependency checks before editing, even if DDL later aborts."
  `(sb-thread:with-mutex ((briefly-wait-for-mutex *write-lock*))
     (when *catalog-read-token*
       (setf *catalog-read-token* nil)
       (sb-thread:barrier (:write)))
     ,@body))

(defmacro with-write-lock-if-needed (&body body)
  "Execute BODY holding *WRITE-LOCK*, acquiring it only if not already held."
  (let ((thunk (gensym "THUNK")))
    `(flet ((,thunk () ,@body))
       (declare (dynamic-extent #',thunk))
       (if (sb-thread:holding-mutex-p *write-lock*)
           (,thunk)
           (with-write-lock (,thunk))))))

(defmacro with-catalog-lock (&body body)
  `(sb-thread:with-mutex (*catalog-lock*) ,@body))

(defmacro with-write-catalog-locks (&body body)
  "Run BODY with the write lock acquired before the catalog lock."
  `(with-write-lock
     (with-catalog-lock ,@body)))

(defmacro with-buffer-lock (&body body)
  `(sb-thread:with-mutex (*buffer-lock*) ,@body))
