;;;; Hold an export slot through base image verification and origin publication.

(in-package #:pg)

;; Reserve a temporary export slot before quiescing mutations.  Copy and sync
;; the image while quiescent, then drop that slot even on failure.  The local
;; bootstrap path's private pin is separate and is not retired by this export.
(defun physical-export-base-backup (directory name)
  "Produce and verify an export under a temporary WAL slot and origin reservation.
The slot is dropped on every exit; a verified origin remains after cancellation."
  (unless *backend* (error "native backup export requires a backend owner"))
  (when (plusp *live-operation-depth*)
    (error "native backup export must start outside a live operation"))
  (unless (wal-valid-replication-slot-name-p name)
    (error "invalid native backup export slot name"))
  (call-with-physical-export-origin-reservation
   (lambda (origin-reservation)
     (call-with-invalidated-slot-cleanup
      (lambda ()
        (sb-thread:with-mutex (*reload-run-lock*)
          (let ((target (with-live-operation
                          (prevent-recovery-primary-operation "native backup export")
                          (when *swank-listener-enabled-p*
                            (error "native backup export requires Swank to be off"))
                          (physical-bootstrap-target directory))))
            (sb-sys:without-interrupts
              (let ((slot nil))
                (unwind-protect
                     (progn
                       (setf slot (with-live-operation
                                    (wal-create-physical-replication-slot
                                     name :immediately-reserve t :temporary t)))
                       (sb-sys:with-local-interrupts
                         (let ((manifest
                                 (with-live-operation-quiescence
                                   (prevent-recovery-primary-operation "native backup export")
                                   (physical-export-origin-capture-backup
                                    target (physical-bootstrap-copy-under-quiescence
                                            target name :export-slot slot)
                                    origin-reservation))))
                           (physical-export-origin-record-backup target manifest slot origin-reservation)
                           manifest)))
                  (when slot (wal-drop-replication-slot name slot))))))))))))

;; Admit only a primary physical sender.  Stage the image under quiescence,
;; then stream it after mutations resume.  On failure in CopyOut, abort the
;; connection and attempt stage cleanup when this backend unwinds.  Startup
;; retries cleanup of abandoned stages in the current owned namespace.
(defun start-native-physical-backup (stream command)
  "Stage and stream a native backup, cleaning the stage on every exit.
A verified origin may outlive a failed or cancelled stream for later inspection."
  (declare (ignore command))
  (with-live-operation
    (unless (and *backend* (eq :physical (backend-replication-mode *backend*))
                 (wal-sender-for-backend))
      (ereport "55000" "native backup requires an admitted physical replication connection"))
    (prevent-recovery-primary-operation "native backup export")
    (when *swank-listener-enabled-p*
      (ereport "55000" "native backup export requires Swank to be off"))
    (sb-thread:with-mutex (*wal-lock*)
      (wal-check-healthy)
      (wal-check-replication-slot-capacity)))
  (call-with-native-backup-copy-out
   stream "BASE_BACKUP_NATIVE"
   (lambda (stage begin-copy)
     (funcall begin-copy)
     (let ((name (string-downcase (format nil "pg_basebackup_~d_~36r" (backend-pid *backend*)
                                          (random (ash 1 64))))))
       (values (physical-export-base-backup stage name))))))
