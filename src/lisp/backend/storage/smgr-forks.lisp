;;;; smgr-forks.lisp -- lifetime and position of shared relation streams.

(in-package #:pg)

(defvar *relation-streams* (make-hash-table :test #'equal))
(defvar *smgr-lock* (sb-thread:make-mutex :name "pg smgr lock"))

(defmacro with-smgr-lock (&body body)
  `(with-observed-mutex (:smgr (briefly-wait-for-mutex *smgr-lock*)) ,@body))

(defstruct smgr-fork
  "One entry per physical fork in the current stream table. USERS includes
threads waiting for the I/O mutex. Only its owner may touch STREAM. A
drained table gives close and sync the same exclusive access to all entries."
  (key nil :read-only t)
  (pgdata *pgdata* :read-only t)
  (mutex (sb-thread:make-mutex :name "pg fork I/O") :read-only t)
  (users 0)
  (version 0)
  stream)

(defvar *smgr-lifecycle-lock* (sb-thread:make-mutex :name "pg storage lifecycle"))
(defvar *smgr-drain* nil)
(defvar *smgr-users* 0)

(defun smgr-wait-for-drain ()
  "Wait for the current barrier without a registry pin. A caller may
have to retry if another drain arrives before it registers."
  (sb-thread:with-mutex (*smgr-lifecycle-lock*)))

(defun smgr-pin-fork (node kind)
  "Pin the registry entry before waiting for its mutex. Return with interrupts
still masked so the caller can install cleanup. During close or sync, wait
outside the registry and retry against the resulting stream table."
  (let ((key (list node kind)))
    (declare (dynamic-extent key))
    (loop
      ;; ALLOW-WITH-INTERRUPTS permits waiting behind a drain. A nested
      ;; mutex would also enable interrupts while updating both counts.
      (sb-sys:without-interrupts
        (with-smgr-lock
          (unless *smgr-drain*
            (let ((file (or (gethash key *relation-streams*)
                            (let ((saved (copy-list key)))
                              (setf (gethash saved *relation-streams*)
                                    (make-smgr-fork :key saved))))))
              (unless (equal *pgdata* (smgr-fork-pgdata file))
                (error "Open relation fork belongs to another data directory"))
              (incf *smgr-users*)
              (incf (smgr-fork-users file))
              (return file)))))
      (smgr-wait-for-drain))))

(defun smgr-fork-registered-p (file)
  "Under the registry lock, check the file identity shared by I/O
versions and scan windows. A drain must finish before either can hit."
  (and (not *smgr-drain*)
       (eq file (gethash (smgr-fork-key file) *relation-streams*))
       (equal *pgdata* (smgr-fork-pgdata file))))

(defun smgr-fork-current-under-lock-p (file version)
  "Check a completed transfer under the registry. Reset can retain the
entry, while close and reopen can reuse a version in a different entry."
  (and (smgr-fork-registered-p file)
       (= version (smgr-fork-version file))))

(defun smgr-unpin-fork (file)
  (with-smgr-lock
    (when (and (zerop (decf (smgr-fork-users file))) (null (smgr-fork-stream file)))
      (remhash (smgr-fork-key file) *relation-streams*))
    (when (and (zerop (decf *smgr-users*)) *smgr-drain*)
      (sb-thread:signal-semaphore *smgr-drain*))))

(defmacro with-smgr-fork ((file node kind) &body body)
  "Own one file position. Release the I/O mutex before the registry pin.
Never acquire WAL under either. Only FORGET needs two forks, main first."
  `(sb-sys:without-interrupts
     (let ((,file (sb-sys:allow-with-interrupts (smgr-pin-fork ,node ,kind))))
       (unwind-protect
            (sb-sys:with-local-interrupts
              (with-observed-mutex (:smgr-io (smgr-fork-mutex ,file)) ,@body))
         (sb-sys:with-deadline (:seconds nil :override t)
           (smgr-unpin-fork ,file))))))

(defun call-with-drained-smgr (function)
  "Block new pins just for a whole-store operation. The last departing
user signals the barrier, including when a waiting thread is cancelled."
  (sb-thread:with-mutex (*smgr-lifecycle-lock*)
    (sb-sys:without-interrupts
      (let ((drain (sb-thread:make-semaphore)))
        (unwind-protect
             (progn
               (when (with-smgr-lock
                       (setf *smgr-drain* drain)
                       (plusp *smgr-users*))
                 (sb-sys:with-local-interrupts (sb-thread:wait-on-semaphore drain)))
               (sb-sys:with-local-interrupts (funcall function)))
          (sb-sys:with-deadline (:seconds nil :override t)
            (with-smgr-lock (setf *smgr-drain* nil))))))))
