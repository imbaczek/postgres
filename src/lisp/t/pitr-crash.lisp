;;;; Run the real startup path under process-local fault hooks.
(require :asdf)
(let ((base (merge-pathnames "../" (uiop:pathname-directory-pathname *load-truename*))))
  (pushnew base asdf:*central-registry* :test #'equal)
  (pushnew (merge-pathnames "vendor/swank/" base) asdf:*central-registry* :test #'equal))
(let ((*compile-verbose* nil) (*load-verbose* nil) (*standard-output* *error-output*))
  (asdf:load-system "pg")
  (asdf:load-system "pg-swank"))

(in-package #:pg)

(defun pitr-crash-at (point)
  "Identify the exact cut before dying without a chance to clean up."
  (when (string-equal (uiop:getenv "PG_PITR_CUT") point)
    (format *error-output* "~&PITR cut ~a~%" point)
    (finish-output *error-output*)
    (sb-posix:kill (sb-posix:getpid) sb-posix:sigkill)))

(defun pitr-control-cut (point state)
  "Distinguish a reached target from earlier progress saves at the same LSN."
  (when (member point '(:before-rename :after-directory-fsync))
    (let* ((path (physical-recovery-control-path))
           (file (if (eq point :before-rename) (make-pathname :type "tmp" :defaults path) path))
           (control (physical-recovery-decode-control
                     (recovery-read-bytes file :maximum +physical-recovery-control-maximum-bytes+)))
           (plan (getf control :archive-plan)))
      (when (and plan (archive-recovery-plan-start plan))
        (cond
          ((= state +db-shutdowned-in-recovery+)
           (when (eq point :after-directory-fsync) (pitr-crash-at :shutdown-saved)))
          ((eq point :before-rename) (pitr-crash-at :before-target-rename))
          (t (pitr-crash-at :target-saved)))))))

(defun pitr-install-crash-hooks ()
  "Arm only the disposable startup process, including pre-listener restore."
  (setf *physical-promotion-test-hook* #'pitr-crash-at
        *physical-recovery-control-test-hook* #'pitr-control-cut
        *physical-store-test-hook*
        (lambda (point store)
          (when (< (physical-store-flushed-lsn store) (physical-store-written-lsn store))
            (when (>= (- (physical-store-written-lsn store)
                         (physical-store-base-lsn store))
                      +wal-segment-size+)
              (pitr-crash-at :large-spool))
            (pitr-crash-at point))))
  (when (string-equal "during-restore" (uiop:getenv "PG_PITR_CUT"))
    (let ((original (symbol-function 'wal-restore-proved-segment)))
      (setf (symbol-function 'wal-restore-proved-segment)
            (lambda (&rest args)
              (multiple-value-prog1 (apply original args)
                (pitr-crash-at :during-restore)))))))

(pitr-install-crash-hooks)
(main)
