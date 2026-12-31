;;;; WAL health, fail-stop publication fences and deterministic interruption points.

(in-package #:pg)

(declaim (ftype function clog-require-no-pending-commits))

(defun wal-require-no-pending-storage ()
  "Require both page and CLOG debt to be absent before changing storage."
  (wal-require-no-pending-page-publication)
  (clog-require-no-pending-commits))

(defun wal-require-ordinary-record-type (type)
  "EOR needs a verified timeline transition, not ordinary batch/progress handling."
  (when (= type +wal-record-end-of-recovery+)
    (wal-invalid-input "end-of-recovery requires a verified timeline transition")))

(defvar *wal-fail-stop-cause-cell* nil
  "Dynamically bound cell retaining the first fail-stop cause in an operation.")

(defun wal-fail-stop (condition)
  "Poison WAL, retain CONDITION on this backend, and request fast shutdown.
Re-signal CONDITION after requesting shutdown."
  (when (and *wal-fail-stop-cause-cell* (not (car *wal-fail-stop-cause-cell*)))
    (setf (car *wal-fail-stop-cause-cell*) condition))
  (setf *wal-poisoned* t)
  (when (fboundp 'note-backend-wal-failure)
    (funcall 'note-backend-wal-failure condition))
  (when (fboundp 'request-fast-shutdown)
    (ignore-errors (funcall (symbol-function 'request-fast-shutdown))))
  (error condition))

(defvar *wal-writer-defers-fail-stop-p* nil
  "True while the primary WAL writer runs a cycle under reload exclusion.")

(defun signal-wal-publication-failure (condition)
  "Poison WAL immediately and preserve the original error.
The writer must leave the reload lock and record its failure before
FINISH-PRIMARY-WAL-WRITER can request shutdown through WAL-FAIL-STOP."
  (when *wal-writer-defers-fail-stop-p*
    (setf *wal-poisoned* t)
    (error condition))
  (wal-fail-stop condition))

(defvar *physical-slot-cold-cleanup-owner* nil
  "First backend requiring cold slot reconciliation. Set under the WAL mutex
and observed by admission without taking the WAL mutex.")

(defun wal-check-healthy ()
  (when *wal-poisoned*
    (error "WAL I/O previously failed; refusing further WAL operations"))
  (values))

(defmacro with-wal-critical (&body body)
  "Hold the WAL mutex while BODY publishes shared state.
Waiting for the mutex is interruptible unless the caller already masks interrupts.
Once acquired, mask interrupts through body execution, error recording and mutex
release. Clean preflight validation errors propagate without poisoning. If WAL
is already poisoned, validation also triggers fail-stop after release; other
errors do likewise. Nonlocal exits need a publication fence. Legacy append and
flush I/O can themselves call fail-stop while the mutex is held."
  (let ((failure (gensym "FAILURE-"))
        (condition (gensym "CONDITION-"))
        (mutex (gensym "MUTEX-"))
        (held (gensym "HELD-"))
        (acquired (gensym "ACQUIRED-"))
        (releasing (gensym "RELEASING-")))
    `(let ((,failure nil) (,mutex *wal-lock*) (,held nil))
       (sb-sys:without-interrupts
         (unwind-protect
              (with-lock-observation (,acquired ,releasing :wal-publish)
                (unwind-protect
                     (progn
                       (sb-sys:allow-with-interrupts
                         (setf ,held (sb-thread:grab-mutex ,mutex)))
                       (,acquired)
                       (handler-case
                           (progn (wal-check-healthy) ,@body)
                         (wal-input-validation-error (,condition)
                           (when *wal-poisoned* (setf ,failure ,condition))
                           (error ,condition))
                         (error (,condition)
                           (setf ,failure ,condition *wal-poisoned* t)
                           (error ,condition))))
                  (when ,held
                    (,releasing)
                    (sb-thread:release-mutex ,mutex))))
           (when ,failure (signal-wal-publication-failure ,failure)))))))

(defmacro with-wal-publication-fence ((begin-publication) &body body)
  "Fence publication begun by BEGIN-PUBLICATION through completion of BODY.
After publication begins, an incomplete body poisons WAL before releasing its
lock. Fence cleanup fail-stops after release on an error or nonlocal exit.
Legacy append and flush I/O handlers may fail-stop earlier
while WAL is held. Retain the first error even if cleanup fails. Mask interrupts
during cleanup, and keep backend termination from replacing a latched WAL failure."
  (let ((started (gensym "STARTED-"))
        (complete (gensym "COMPLETE-"))
        (body-complete (gensym "BODY-COMPLETE-"))
        (failure (gensym "FAILURE-"))
        (condition (gensym "CONDITION-"))
        (record (gensym "RECORD-")))
    `(let ((,started nil) (,complete nil) (,body-complete nil) (,failure nil))
       (flet ((,begin-publication () (setf ,started t))
              (,record (,condition)
                (when (and ,started (not ,failure))
                  (setf ,failure ,condition))))
         (sb-sys:without-interrupts
           (unwind-protect
                (handler-bind ((error #',record))
                  (multiple-value-prog1
                      (sb-sys:allow-with-interrupts
                        (with-wal-critical
                          (unwind-protect
                               (handler-bind ((error #',record))
                                 (multiple-value-prog1 (progn ,@body)
                                   (setf ,body-complete t)))
                            (when (and ,started (not ,body-complete))
                              (setf *wal-poisoned* t)))))
                    (setf ,complete t)))
             (when (and ,started (not ,complete))
               (signal-wal-publication-failure
                (or ,failure
                    (make-condition 'simple-error
                                    :format-control "WAL publication exited before completion"
                                    :format-arguments nil))))))))))

(defun wal-test-pause (point &key sync-output)
  "Pause at POINT. SYNC-OUTPUT preserves pending WAL bytes without a flush claim."
  (when (and *wal-test-pause-at*
             (string= *wal-test-pause-at* (string-downcase (symbol-name point))))
    (when sync-output
      (wal-sync-output-bytes *wal-output-stream* *wal-new-segments*))
    (let ((marker (merge-pathnames
                   (format nil "test-paused-~a"
                           (string-downcase (symbol-name point)))
                   (wal-directory)))
          (resume (merge-pathnames
                   (format nil "test-resume-~a"
                           (string-downcase (symbol-name point)))
                   (wal-directory))))
      (with-open-file (stream marker :direction :output :if-exists :supersede
                                     :if-does-not-exist :create)
        (format stream "paused~%")
        (finish-output stream)
        (fsync-stream stream))
      (loop until (probe-file resume) do (sleep 0.1))
      (ignore-errors (delete-file resume))
      (ignore-errors (delete-file marker))))
  (values))

(defun wal-test-pause-once (point)
  "Pause once at POINT when the test environment selected that hook."
  ;; WAL-INIT selects the hook at startup. Only claiming it needs the mutex.
  (when (and *wal-test-pause-at*
             (string= *wal-test-pause-at* (string-downcase (symbol-name point)))
             (sb-thread:with-mutex (*wal-test-pause-lock*)
               (unless *wal-test-pause-fired*
                 (setf *wal-test-pause-fired* t))))
    (wal-test-pause point))
  (values))

(defun wal-revoke-clean-token-under-lock ()
  "Exclude optimistic readers before a new authority becomes visible.
Even an empty handoff can recycle a map without a dirty install."
  (when *wal-clean-read-token*
    (sb-thread:barrier (:write) (setf *wal-clean-read-token* nil))))
