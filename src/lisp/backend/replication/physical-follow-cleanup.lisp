;;;; Retire asynchronous source connections and controller work.

(in-package #:pg)

(defvar *physical-follow-cleanup-retry-after* (make-hash-table :test #'equal))

(defvar *physical-follow-cleanup-last* nil)

(defun physical-follow-cleanup-register-client (client)
  (with-physical-follow-lock
    (when *physical-follow-controller-stopping-p*
      (error 'physical-follow-controller-cancelled :format-control "follow cleanup is stopping"))
    (setf *physical-follow-cleanup-client* client))
  client)

(defun physical-follow-cleanup-connect (entry)
  "Reconnect using the retired pin's frozen owner, including its saved credential."
  (let ((client nil) (accepted nil))
    (unwind-protect
         (progn
           (if (getf entry :connection)
               (setf client
                     (physical-libpq-connect-frozen
                      (physical-libpq-helper-path
                       :on-spawn (lambda (resolver)
                                   (setf client resolver)
                                   (physical-follow-cleanup-register-client resolver)))
                      (physical-libpq-frozen-profile-from-datum (getf entry :connection))
                      :on-spawn (lambda (channel)
                                  (sb-sys:without-interrupts
                                    (physical-follow-cleanup-register-client channel)
                                    (setf client channel)))))
               (progn
                 (setf client
                       (sb-ext:with-timeout 10
                         (pg-client-connect (getf entry :host) (getf entry :port) "postgres"
                                            :application-name "pg_lisp_follow_cleanup"
                                            :replication-p t)))
                 (physical-follow-cleanup-register-client client)))
           (setf accepted t)
           client)
      (unless accepted
        (physical-client-close client)
        (with-physical-follow-lock
          (when (eq client *physical-follow-cleanup-client*)
            (setf *physical-follow-cleanup-client* nil)))))))

(defun physical-follow-controller-cleanup (entry)
  "Retry exact remote retirement outside command exclusion. Remove the durable
queue entry only after acknowledgment and a fresh local state check. A revoked
old credential leaves the entry queued for a later retry."
  (let ((client nil))
    (unwind-protect
         (handler-case
             (progn
               (setf client (physical-follow-cleanup-connect entry))
               (sb-ext:with-timeout 10
                 (ecase (getf entry :kind)
                   (:follow (pg-client-native-abort client (getf entry :pin) (getf entry :request)))
                   (:bootstrap (pg-client-native-release-bootstrap
                                client (getf entry :pin) (getf entry :request)))))
               (sb-thread:with-mutex (*physical-follow-command-lock*)
                 (with-live-operation
                   (when (probe-file (physical-follow-config-path))
                     (let* ((config (physical-follow-read-config))
                            (state (physical-follow-remember-config-timeline config)))
                       (when (and (not (getf state :preparing))
                                  (or (not (fifth config)) (eq :active (getf (fifth config) :phase)))
                                  (not (equal (getf entry :pin) (fourth config)))
                                  (member entry (getf state :cleanup) :test #'equal))
                         (setf (getf state :cleanup) (remove entry (getf state :cleanup) :test #'equal))
                         (physical-follow-controller-save-config
                          (physical-follow-with-controller config state)))))))
               (with-physical-follow-lock
                 (remhash entry *physical-follow-controller-errors*))
               (remhash entry *physical-follow-cleanup-retry-after*))
           ((or error sb-ext:timeout) (condition)
             (physical-follow-controller-record-error entry condition)
             (setf (gethash entry *physical-follow-cleanup-retry-after*)
                   (+ (get-internal-real-time) (* 5 internal-time-units-per-second)))))
      (physical-client-close client)
      (with-physical-follow-lock
        (when (eq client *physical-follow-cleanup-client*)
          (setf *physical-follow-cleanup-client* nil))))))

(defun physical-follow-controller-next-cleanup (config)
  (let* ((state (physical-follow-controller-state config))
         (queue (getf state :cleanup))
         (position (position *physical-follow-cleanup-last* queue :test #'equal))
         (ordered (if position
                      (append (nthcdr (1+ position) queue) (subseq queue 0 (1+ position)))
                      queue)))
    (unless (or (getf state :preparing)
                (and (fifth config) (not (eq :active (getf (fifth config) :phase)))))
      (find-if (lambda (entry)
                 (and (not (equal (getf entry :pin) (fourth config)))
                      (<= (gethash entry *physical-follow-cleanup-retry-after* 0)
                          (get-internal-real-time))))
               ordered))))
