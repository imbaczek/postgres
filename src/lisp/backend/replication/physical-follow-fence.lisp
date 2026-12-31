;;;; Lock order, generation fences and publication scopes for native follow.

(in-package #:pg)

(declaim (type sb-thread:mutex *physical-follow-generation-lock*
               *physical-follow-command-lock* *physical-follow-lock*))

(defvar *physical-follow-lock* (sb-thread:make-mutex :name "native physical follow lifecycle"))

(defvar *physical-follow-command-lock* (sb-thread:make-mutex :name "native physical follow commands"))

(defmacro with-physical-follow-lock (&body body)
  "Execute BODY holding *PHYSICAL-FOLLOW-LOCK*."
  `(sb-thread:with-mutex (*physical-follow-lock*)
     ,@body))

(defvar *physical-follow-generation-lock*
  (sb-thread:make-mutex :name "native physical follow generation"))

(defun call-with-physical-follow-generation-fence (function)
  "Run local generation checks and effects under a reentrant fence.
Callers establish admission when needed; acquire this fence before the follow
lock, and release the follow lock before taking the store mutex."
  (if (sb-thread:holding-mutex-p *physical-follow-generation-lock*)
      (funcall function)
      (progn
        (when (sb-thread:holding-mutex-p *physical-follow-lock*)
          (error "generation fence must precede the follow lifecycle lock"))
        (sb-thread:with-mutex (*physical-follow-generation-lock*)
          (funcall function)))))

(declaim (inline checked-follow-publication-fence))

(defun checked-follow-publication-fence ()
  "Publication takes the generation lock before reading or rotating a source."
  (let ((mutex *physical-follow-generation-lock*)
        (store *physical-receive-store*))
    (when (or (sb-thread:holding-mutex-p mutex)
              (sb-thread:holding-mutex-p *physical-follow-lock*)
              (sb-thread:holding-mutex-p *startup-configuration-lock*)
              (sb-thread:holding-mutex-p *wal-sender-lock*)
              (sb-thread:holding-mutex-p *wal-lock*)
              (and store (sb-thread:holding-mutex-p (physical-store-mutex store))))
      (error "physical follow publication must acquire its generation fence first"))
    mutex))

(defmacro with-follow-publication-lock ((mutex &optional after-release) &body body)
  "Keep publication, unlock and any notification in one interrupt mask.
Only the initial wait may accept cancellation under the caller's mask.
GRAB-MUTEX blocks until acquired. The cleanup after release runs even on
a cancelled wait, which WITH-MUTEX alone would leave to the caller."
  (let* ((lock (gensym "LOCK-"))
         (publish
           `(progn
              (sb-sys:allow-with-interrupts (sb-thread:grab-mutex ,lock))
              (unwind-protect (progn ,@body)
                (sb-thread:release-mutex ,lock)))))
    `(let ((,lock ,mutex))
       (sb-sys:without-interrupts
         ,(if after-release `(unwind-protect ,publish ,after-release) publish)))))

(defun call-with-physical-follow-generation-publication (function after-release)
  "Call FUNCTION under the non-reentrant generation fence.
Do not enter while holding the generation, follow, configuration, sender, WAL
or receive-store mutex. The initial wait is interruptible according to the
caller's mask. Run FUNCTION, unlock and AFTER-RELEASE with interrupts masked;
call AFTER-RELEASE on unwind too. Return FUNCTION's values."
  (with-follow-publication-lock ((checked-follow-publication-fence) (funcall after-release))
    (funcall function)))

(defun call-with-physical-follow-worker-publication (generation-p function)
  "Publish workers while holding the requested lifecycle locks.
Neither generation nor follow lock may already be held; the command lock is
allowed. GENERATION-P selects generation then follow; NIL takes follow alone.
The outermost wait is interruptible according to the caller's mask. Once the
generation lock is held, the follow wait is masked; follow critical sections
must stay bounded. FUNCTION, failure cleanup and both unlocks are masked.
Pending interrupts can be delivered after unlock."
  (let ((generation *physical-follow-generation-lock*)
        (follow *physical-follow-lock*))
    (when (or (sb-thread:holding-mutex-p generation)
              (sb-thread:holding-mutex-p follow))
      (error "worker publication requires unowned generation and follow locks"))
    (if generation-p
        (with-follow-publication-lock (generation)
          ;; Never reopen the interrupt window while the generation lock is held.
          (sb-thread:grab-mutex follow)
          (unwind-protect (funcall function)
            (sb-thread:release-mutex follow)))
        (with-follow-publication-lock (follow)
          (funcall function)))))

(defmacro with-physical-follow-controller-publication ((obsolete) &body body)
  "Publish under the generation fence.
The caller already owns command and reload exclusion and quiescence. Fence
acquisition is interruptible unless the caller already masked interrupts;
publication and cleanup are masked. OBSOLETE receives exact sender backends to
notify after fence release, including on unwind. Keep preparation and worker
joins outside this fence; use it for native publication and source rotation."
  `(let ((,obsolete nil))
     (unless (and (zerop *live-operation-depth*)
                  (eq *live-operation-quiescence-owner-thread* sb-thread:*current-thread*)
                  (sb-thread:holding-mutex-p *physical-follow-command-lock*)
                  (sb-thread:holding-mutex-p *reload-run-lock*))
       (error "controller publication requires command, reload and quiescence ownership"))
     (with-follow-publication-lock ((checked-follow-publication-fence)
                                    (sync-replication-notify-obsolete-senders ,obsolete))
       ,@body)))

(defmacro with-physical-follow-generation-operation (&body body)
  "Enter admission before fencing receiver-local checks and effects."
  `(progn
     (when (and (zerop *live-operation-depth*)
                (sb-thread:holding-mutex-p *physical-follow-generation-lock*))
       (error "cannot enter admission while holding the follow generation fence"))
     (with-live-operation
       (call-with-physical-follow-generation-fence
        (lambda () ,@body)))))
