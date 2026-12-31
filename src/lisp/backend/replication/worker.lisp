;;;; Start a subscription or resume from durable progress.

(in-package #:pg)

(defun logical-subscription-run (options)
  (with-pg-client (target (logical-startup-target-client options))
    (pg-client-query target
                     (format nil "SELECT pg_lisp_acquire_subscription(~a)"
                             (logical-sql-literal (logical-subscription-options-slot-name options))))
    (when (eq (logical-subscription-options-mode options) :standard)
      (return-from logical-subscription-run (logical-standard-subscription-run options target)))
    (let* ((slot (logical-subscription-options-slot-name options))
           (progress (handler-case (logical-read-progress target slot)
                       (pg-client-error (condition)
                         (unless (string= "42P01" (pg-client-error-sqlstate condition))
                           (error condition))
                         nil)))
           (config (when progress (logical-read-subscription-config target slot))))
      ;; Reject endpoint and allowlist changes before opening a publisher
      ;; connection; then pin resumes to the publisher incarnation too.
      (logical-validate-resume-config options progress config nil)
      (setf (logical-subscription-options-source-identity options)
            (logical-read-source-identity options))
      (logical-validate-resume-config options progress config)
      (logical-ensure-progress-table target)
      (cond
        ((null progress)
         (logical-create-copy-state options target))
        ((string= (or (getf progress :state) "") "copying")
         (logical-copy-or-reseed options target progress))
        ((string= (or (getf progress :state) "") "ready") nil)
        (t (error "unknown subscriber progress state ~s"
                  (getf progress :state))))
      (let* ((refreshed
               (logical-read-progress
                target (logical-subscription-options-slot-name options)))
             (marker-text (getf refreshed :lsn)))
        (unless (and marker-text
                     (string= (getf refreshed :state) "ready"))
          (error "subscriber initial copy did not reach ready state"))
        (logical-run-stream
         options target (parse-replication-lsn marker-text))))))

(defun logical-subscription-main ()
  (handler-case
      (let ((options (parse-logical-subscription-args
                      (cdr sb-ext:*posix-argv*))))
        (if (eq options :help)
            (format t "usage: pg-lisp-subscribe --slot NAME --table TABLE [--table TABLE] [--mode extension|standard] [--publication NAME] [--binary-bytea] [--binary-copy] [--source-host HOST] [--source-port PORT] [--source-database DB] [--target-host HOST] [--target-port PORT] [--target-database DB]~%")
            (logical-subscription-run options)))
    (error (condition)
      (format *error-output* "pg-lisp-subscribe: ~a~%" condition)
      (finish-output *error-output*)
      (sb-ext:exit :code 1))))
