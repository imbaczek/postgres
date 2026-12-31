;;;; Start standby streaming and its restartpoint worker.

(in-package #:pg)

(defun physical-recovery-open-receive-store (&key create on-open)
  ;; Forward ON-OPEN so the caller can capture the validated store before
  ;; the opener returns and take responsibility for its cleanup.
  (let ((directory (physical-recovery-spool-directory)))
    (when create
      (wal-ensure-directory-durable directory))
    (physical-store-open directory (getf *physical-recovery-state* :system-id)
                         (getf *physical-recovery-state* :timeline)
                         :create create :start-lsn (getf *physical-recovery-state* :end)
                         :retained-identity (physical-recovery-retained-identity)
                         :retained-directory (physical-recovery-retained-directory)
                         :on-open on-open)))

(defun physical-recovery-open-clog-redo ()
  ;; Open once when streaming starts. Keep the old stream if opening fails.
  (sb-thread:with-mutex (*clog-lock*)
    (let ((replacement nil) (installed nil) (previous *clog-stream*))
      (unwind-protect
           (sb-sys:without-interrupts
             (setf replacement (open (clog-path) :direction :io
                                                 :element-type '(unsigned-byte 8)
                                                 :if-exists :overwrite :if-does-not-exist :error))
             (when (< (file-length replacement) (gethash previous *clog-stream-extents* 0))
               (ereport "XX001" "transaction status file ~a is truncated" (clog-path)))
             (clog-install-stream-under-lock replacement)
             (setf installed t)
             (when previous (close previous)))
        (when (and replacement (not installed)) (close replacement)))))
  (values))

(defun physical-recovery-enable-streaming (&key (start-worker t))
  "Enter restartable native receive/replay, retaining all WAL from the base.
Direct control operation; does not promote, follow a network source or coordinate."
  (check-physical-recovery-worker-start)
  (unless (recovery-in-progress-p) (error "streaming requires a verified recovery base"))
  (when (plusp *live-operation-depth*) (error "streaming setup requires its own admission gate"))
  (sb-thread:with-mutex (*reload-run-lock*)
    (with-live-operation-quiescence
      (check-physical-recovery-worker-start)
      (when *swank-listener-enabled-p* (error "streaming setup requires Swank to be off"))
      (when (physical-recovery-reader-conflict-p) (return-from physical-recovery-enable-streaming :deferred))
      (unless *physical-receive-store*
        ;; A process may have stopped after spool creation but before phase 2.
        ;; Reuse only an empty, valid spool with this exact base and identity.
        (let ((existing (probe-file (merge-pathnames "receive.control"
                                                     (physical-recovery-spool-directory))))
              (store nil) (previous *clog-stream*) (success nil))
          (unwind-protect
               (progn
                 (physical-recovery-open-receive-store
                  :create (not existing) :on-open (lambda (opened) (setf store opened)))
                 (unless (= (physical-store-base-lsn store) (physical-store-flushed-lsn store)
                            (getf *physical-recovery-state* :end))
                   (error "unattached receive spool is not an empty base continuation"))
                 (physical-recovery-open-clog-redo)
                 (physical-recovery-save-progress *last-replay-lsn* *next-xid*)
                 (physical-recovery-reset-replay-history)
                 ;; Set the phase and store with interrupts deferred, then mark success.
                 ;; Worker startup follows this ownership transition.
                 (sb-sys:without-interrupts
                   (setf (getf *physical-recovery-state* :phase) 2
                         *physical-receive-store* store
                         success t)))
            ;; A changed CLOG stream fences recovery on failure.  Nested cleanup
            ;; still closes the captured store if closing that stream exits.
            (unless success
              (unwind-protect
                   (unless (eq previous *clog-stream*)
                     (setf *physical-recovery-failed-p* t)
                     (unwind-protect
                          (when *clog-stream* (close *clog-stream*))
                       (setf *clog-stream* nil)))
                (when store (physical-store-close store)))))))
      (when start-worker (physical-restartpoint-start-worker))
      (getf *physical-recovery-state* :phase))))
