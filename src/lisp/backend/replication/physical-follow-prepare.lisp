;;;; Connect to a candidate source and persist preparation before proof.

(in-package #:pg)

(defun physical-follow-controller-save-config (config)
  (physical-follow-save-config config)
  (unless (equal config (physical-follow-read-config))
    (error "native follow controller config readback differs"))
  config)

(defun physical-follow-operation-initial-config (operation)
  "Capture the policy and check the local route before contacting the source.
Only a route needing discovery requires cleanup capacity.  The captured policy
object remains the operation's authority until completion or cancellation."
  (sb-thread:with-mutex (*physical-follow-command-lock*)
    (with-live-operation
      (physical-follow-operation-check operation)
      (let* ((config (physical-follow-read-config))
             (state (physical-follow-controller-state config))
             (runtime *physical-follow-runtime*))
        (when (or (physical-follow-cleanup-only-p config) (getf state :preparing)
                  (and (fifth config) (not (eq :active (getf (fifth config) :phase)))))
          (error "native follow transition is already pending or has no current source"))
        (physical-follow-check-unowned-bootstrap-base
         config (physical-recovery-verify-base-state))
        (let* ((policy (getf *physical-recovery-state* :timeline-policy))
               (decision (sb-thread:with-mutex ((physical-store-mutex *physical-receive-store*))
                           (physical-follow-policy-selection
                            policy (physical-store-retained-history *physical-receive-store*)))))
          (setf (getf (physical-follow-operation-context operation) :timeline-policy) policy
                (getf (physical-follow-operation-context operation) :policy-captured-p) t
                (getf (physical-follow-operation-context operation) :local-decision) decision)
          (when (and (eq :discover (getf decision :action))
                     (>= (length (getf state :cleanup)) +physical-follow-cleanup-capacity+))
            (error "native follow cleanup queue is full")))
        (when (and (physical-follow-operation-runtime operation)
                   (not (eq runtime (physical-follow-operation-runtime operation))))
          (error "native follow transition refers to a replaced receiver"))
        (setf (physical-follow-operation-runtime operation) runtime
              (physical-follow-operation-config operation) config)
        config))))

(defun physical-follow-operation-register-client (operation client)
  "Publish the child early so cancellation can stop it, checking for late cancellation."
  (with-physical-follow-lock
    (physical-follow-require-generation (getf (physical-follow-operation-context operation) :generation))
    (when (getf (physical-follow-operation-context operation) :configured-p)
      (physical-follow-check-desired-active (getf (physical-follow-operation-context operation) :generation)))
    (when (or (physical-follow-operation-cancelled-p operation)
              *physical-follow-controller-blocked-p* *physical-follow-controller-stopping-p*)
      (error 'physical-follow-controller-cancelled
             :format-control "native follow connection was canceled"))
    (setf (physical-follow-operation-client operation) client))
  client)

(defun physical-follow-operation-connect (operation)
  "Connect the requested source and register its client for cancellation."
  (let ((client nil) (accepted nil)
                     (profile (getf (physical-follow-operation-context operation) :requested-profile)))
    (unwind-protect
         (progn
           (if profile
               (progn
                 (setf client
                       (physical-libpq-connect
                        (physical-libpq-helper-path
                         :on-spawn (lambda (resolver)
                                     (setf client resolver)
                                     (physical-follow-operation-register-client operation resolver))) profile
                        :on-spawn (lambda (channel)
                                    (sb-sys:without-interrupts
                                      (physical-follow-operation-register-client operation channel)
                                      (setf client channel)))))
                 (let* ((info (physical-libpq-channel-info client))
                        (host (physical-libpq-display-octets
                               (physical-libpq-connection-info-host info)))
                        (owner (physical-libpq-frozen-profile-datum
                                (make-physical-libpq-frozen-profile info))))
                   (setf (physical-follow-operation-host operation)
                         (subseq host 0 (min 255 (length host)))
                         (physical-follow-operation-port operation)
                         (physical-libpq-connection-info-port info)
                         (getf (physical-follow-operation-context operation) :accepted-source)
                         (physical-follow-source-copy
                          (list :conninfo (physical-libpq-profile-conninfo-datum profile)
                                :fallback (physical-libpq-profile-fallback profile)
                                :owner owner)))))
               (progn
                 (setf client (sb-ext:with-timeout 10
                                (pg-client-connect (physical-follow-operation-host operation)
                                                   (physical-follow-operation-port operation) "postgres"
                                                   :application-name "pg_lisp_follow_prepare"
                                                   :replication-p t)))
                 (setf (sb-bsd-sockets:sockopt-tcp-nodelay (pg-client-socket client)) t)
                 (physical-follow-operation-register-client operation client)))
           (setf accepted t)
           client)
      (unless accepted
        (physical-client-close client)
        (with-physical-follow-lock
          (when (eq client (physical-follow-operation-client operation))
            (setf (physical-follow-operation-client operation) nil)))))))

(defun physical-follow-fresh-attempt-name (prefix config)
  "Generate an attempt pin distinct from every retained pin name."
  (unless (and (wal-valid-replication-slot-name-p prefix) (<= (length prefix) 30))
    (error "follow pin prefix must be a valid name of at most 30 characters"))
  (let ((state (physical-follow-controller-state config)))
    (loop for name = (format nil "~a_~(~32,'0x~)" prefix (random (ash 1 128) (make-random-state t)))
          unless (or (equal name (fourth config))
                     (equal name (getf (getf state :preparing) :pin))
                     (equal name (getf (getf state :unowned-bootstrap) :pin))
                     (find name (getf state :cleanup)
                           :key (lambda (entry) (getf entry :pin)) :test #'equal))
            return name)))

(defun physical-follow-preparation-entry (operation slot coordinates)
  (physical-follow-cleanup-with-owner
   (list :kind :follow :host (physical-follow-operation-host operation)
         :port (physical-follow-operation-port operation) :pin slot :request coordinates)
   (getf (physical-follow-operation-context operation) :accepted-source)))

(defun physical-follow-operation-source-state (operation state)
  (let ((copy (physical-follow-controller-copy state))
        (source (getf (physical-follow-operation-context operation) :accepted-source))
        (slot (physical-follow-public-slot-copy
               (getf (physical-follow-operation-context operation) :requested-slot))))
    (if source
        (setf (getf copy :source) (physical-follow-source-copy source))
        (remf copy :source))
    (if slot (setf (getf copy :public-slot) slot) (remf copy :public-slot))
    copy))

(define-condition physical-follow-observation-save-failed (error)
  ((cause :initarg :cause :reader physical-follow-observation-save-cause))
  (:documentation "A retryable failure to persist an observed namespace bound.")
  (:report (lambda (condition stream)
             (format stream "could not save observed follow timeline: ~a"
                     (physical-follow-observation-save-cause condition)))))

(defun physical-follow-operation-current-config (operation)
  "Recheck operation ownership and effective route under command exclusion.
Use the fresh saved config so namespace-only changes are retained."
  (unless (sb-thread:holding-mutex-p *physical-follow-command-lock*)
    (error "follow operation state check requires command exclusion"))
  (physical-follow-operation-check operation)
  (let ((current (physical-follow-read-config))
        (expected (physical-follow-operation-config operation)))
    (unless (and (equal (physical-follow-effective-config current)
                        (physical-follow-effective-config expected))
                 (eq *physical-follow-runtime* (physical-follow-operation-runtime operation)))
      (error "current follow receiver changed during source discovery"))
    current))

(defun physical-follow-operation-remember-source (operation timeline &optional (system-id (getf *physical-recovery-state* :system-id)))
  "Record a checked source ID before attempting its durable config update.
The process-local maximum survives cancellation or a pre-rename save failure.
Admission and the generation fence protect the config update. The saved bound
grants no source or WAL authority and creates no PREPARE debt."
  (sb-thread:with-mutex (*physical-follow-command-lock*)
    (unless (= system-id (getf *physical-recovery-state* :system-id))
      (error "observed follow source belongs to a different cluster"))
    (when (eql 2 (getf *physical-recovery-state* :phase))
      (physical-follow-observe-timeline system-id timeline))
    (with-physical-follow-generation-operation
      (let ((current (physical-follow-operation-current-config operation)))
        (let* ((state (physical-follow-remember-timeline
                       (physical-follow-remember-config-timeline current)
                       (or (physical-follow-observed-timeline system-id) timeline)))
               (known (getf state :known-timeline))
               (changed (> known (or (getf (physical-follow-controller-state current) :known-timeline) 1))))
          (when changed
            (setf current (physical-follow-with-controller current state))
            (physical-follow-config-image current))
          (sb-sys:without-interrupts
            (when changed
              (handler-case (physical-follow-controller-save-config current)
                (error (condition)
                  (error 'physical-follow-observation-save-failed :cause condition))))
            (setf (physical-follow-operation-config operation) current))
          (physical-follow-operation-check operation)
          known)))))
