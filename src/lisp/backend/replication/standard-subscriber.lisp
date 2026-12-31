;;;; Coordinate publication validation, initial copy and resume.

(in-package #:pg)

(defun logical-standard-subscription-run (options target)
  "Validate source and progress before creating target state or starting copy."
  (let ((state (handler-case (logical-standard-read-state target options)
                 (pg-client-error (condition)
                   (unless (string= "42P01" (pg-client-error-sqlstate condition))
                     (error condition))
                   nil))))
    (when (and (null state)
               (logical-standard-legacy-progress-p
                target (logical-subscription-options-slot-name options)))
      (error "legacy subscription progress exists; standard mode cannot reset it"))
    (logical-standard-validate-state options state nil)
    (with-pg-client (source (logical-startup-source-client options))
      (setf (logical-subscription-options-source-identity options)
            (logical-standard-source-identity options source))
      (logical-standard-validate-state options state)
      ;; Probe on a fresh startup connection. C returns 42883, which would
      ;; abort the imported copy snapshot if this ran in that transaction.
      (handler-case
          (let ((rows (pg-client-query source "SELECT pg_catalog.pg_lisp_transactional_ddl_supported()")))
            (unless (equalp rows '(#("t")))
              (error "standard mode cannot copy a native publisher with a partition hierarchy")))
        (pg-client-error (condition)
          (unless (string= "42883" (pg-client-error-sqlstate condition))
            (error condition))))
      (logical-standard-validate-publication source options))
    (logical-standard-ensure-state-table target)
    (when state
      (setf (logical-subscription-options-actual-slot options) (getf state :actual-slot)))
    (cond ((null state) (logical-standard-create-copy-state options target))
          ((member (getf state :state) '("creating" "copying") :test #'equal)
           (logical-standard-resume-copy options target state))
          ((equal "ready" (getf state :state)) nil)
          (t (error "unknown standard subscription state")))
    (let ((ready (logical-standard-read-state target options)))
      (unless (and (equal "ready" (getf ready :state)) (getf ready :lsn))
        (error "standard initial copy did not reach READY"))
      (setf (logical-subscription-options-actual-slot options) (getf ready :actual-slot))
      (logical-run-stream options target (parse-replication-lsn (getf ready :lsn))))))
