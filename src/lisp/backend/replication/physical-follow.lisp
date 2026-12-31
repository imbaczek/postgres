;;;; Manual follow commands, timeline selection and startup of the saved source.
(in-package #:pg)

(defun physical-follow-start (host port pin)
  "Enable an accepted endpoint without replacing its binding or cleanup queue."
  (physical-follow-call-with-manual-source
   (lambda (generation)
     (physical-follow-endpoint-check host port pin)
     (physical-follow-call-with-controller-blocked
      (lambda ()
        (sb-thread:with-mutex (*physical-follow-command-lock*)
          (check-physical-recovery-worker-start)
          (let* ((saved (when (probe-file (physical-follow-config-path))
                          (physical-follow-read-config)))
                 (config (list 1 host port pin)))
            (when *physical-follow-runtime*
              (error "stop the existing native physical follow runtime first"))
            (when (and saved (> (length saved) 4))
              (unless (equal (subseq saved 0 4) config)
                (error "use follow retarget to replace an accepted endpoint"))
              (let ((state (physical-follow-controller-state saved)))
                (when (or (getf state :preparing)
                          (eq :pending (getf (fifth saved) :phase)))
                  (error "follow start requires a reconciled binding"))
                (setf (getf state :enabled) t
                      config (physical-follow-with-controller saved state))))
            (when (eq :deferred (physical-recovery-enable-streaming))
              (return-from physical-follow-start :deferred))
            (physical-follow-check-launch config)
            (with-live-operation (physical-follow-controller-save-config config))
            (physical-follow-launch config generation)))))
     (physical-follow-controller-start-worker)
     :started)))

(defun physical-follow-stop ()
  "Stop receipt and replay while preserving accepted bindings and cleanup work.
An unattached standby rejects this operation; use replay pause instead.
A successful manual stop suspends configured reconciliation for this generation."
  (physical-follow-call-with-manual-source
   (lambda (generation)
     (declare (ignore generation))

     (with-live-operation
       (check-recovery-available)
       (when *physical-shutdown-state* (check-physical-recovery-work)))
     (physical-follow-call-with-controller-blocked
      (lambda ()
        (sb-thread:with-mutex (*physical-follow-command-lock*)
          (with-live-operation
            (check-recovery-available)
            (when *physical-shutdown-state* (check-physical-recovery-work)))
          (when (and (probe-file (physical-follow-config-path))
                     (physical-follow-unattached-p (physical-follow-read-config)))
            (error "unattached standby replay cannot be disabled by follow stop"))
          (physical-follow-quiesce-runtime)
          (sb-thread:with-mutex (*reload-run-lock*)
            (with-live-operation-quiescence
              (check-recovery-available)
              (when (probe-file (physical-follow-config-path))
                (let* ((config (physical-follow-read-config))
                       (state (physical-follow-controller-state config)))
                  (when (or (getf state :preparing)
                            (eq (getf (fifth config) :phase) :pending))
                    (error "follow stop cannot discard an unresolved transition"))
                  (when (fifth config) (physical-follow-controller-check-current config))
                  (if (= (length config) 4)
                      (progn (delete-file (physical-follow-config-path))
                             (fsync-directory *pgdata*))
                      (progn
                        (setf (getf state :enabled) nil)
                        (physical-follow-controller-save-config
                         (physical-follow-with-controller config state))))))))
          :stopped))))))

(defun physical-follow-retarget-source (generation host port prefix profile slot)
  "Run a manual transition after each transport has validated its source options."
  (physical-follow-endpoint-check host port prefix)
  (unless (<= (length prefix) 30) (error "follow pin prefix exceeds 30 characters"))
  (when (eq :deferred (physical-follow-ensure-attachment-state))
    (return-from physical-follow-retarget-source :deferred))
  (physical-follow-controller-start-worker :force t)
  (let ((operation (physical-follow-start-operation host port prefix nil profile slot generation)))
    (sb-thread:join-thread (physical-follow-operation-thread operation))
    (when (physical-follow-operation-error operation)
      (error "native follow transition failed: ~a" (physical-follow-operation-error operation)))
    (physical-follow-operation-result operation)))

(defun physical-follow-retarget (host port &optional (prefix "follow"))
  "Attach or retarget to the direct endpoint on a fresh pin, synchronously."
  (physical-follow-call-with-manual-source
   (lambda (generation)
     (physical-follow-retarget-source generation host port prefix nil :inherit))))

(defun physical-follow-retarget-conninfo (conninfo &key (prefix "follow") (fallback (physical-libpq-default-fallback)) slot (mode :database))
  "Attach or retarget native follow using a libpq profile.
MODE defaults to :DATABASE; :PHYSICAL selects physical replication.
Unless supplied, FALLBACK uses cluster_name or walreceiver when it is empty.
SLOT is NIL or a normalized public slot name of 1 to 63 lowercase ASCII letters,
digits or underscores. Omission and explicit NIL both request no public slot.
The source slot must already exist. Preparation and failures before publication
preserve the old accepted slot. After publication, acceptance follows the durable
binding and restart reconciliation; the old slot may not be restored."
  (physical-follow-call-with-manual-source
   (lambda (generation)
     (let ((profile (make-physical-libpq-profile conninfo :fallback fallback :mode mode))
           (slot (physical-follow-public-slot-copy slot)))
       (physical-follow-retarget-source generation "libpq" 5432 prefix profile slot)))))

(defun physical-recovery-select-history (target history-text eor-bytes)
  "Select receive history under follow-command, reload and quiescence exclusion.
Block the controller and cancel and join its operation before taking those locks.
The follow runtime must already be stopped. The caller must independently verify
remote system identity, exact prefix and retention before this private control.
Selection, control write and source rotation run under the generation fence;
old senders are notified after release. A failure after selection work begins
fences recovery."
  (when (plusp *live-operation-depth*) (error "history selection requires its own operation admission"))
  (physical-follow-call-with-controller-blocked
   (lambda ()
     (sb-thread:with-mutex (*physical-follow-command-lock*)
       (check-physical-recovery-worker-start)
       (when *physical-follow-runtime* (error "stop native follow before selecting receive history"))
       (sb-thread:with-mutex (*reload-run-lock*)
         (with-live-operation-quiescence
           (check-physical-recovery-worker-start)
           (unless (and *physical-receive-store* (eql 2 (getf *physical-recovery-state* :phase)))
             (error "history selection requires streaming recovery"))
           (let ((history (timeline-check-lineage (timeline-parse-history target history-text)))
                 (finished nil))
             (unless (physical-store-history-extends-p
                      (timeline-read-history (getf *physical-recovery-state* :timeline)) history)
               (error "receive history changes immutable base ancestry"))
             (with-physical-follow-controller-publication (obsolete)
               (check-physical-recovery-worker-start)
               (unwind-protect
                    (progn
                      (physical-store-select-history *physical-receive-store* target history-text eor-bytes)
                      (physical-recovery-publish-selected-history *physical-receive-store*)
                      (let ((candidate (physical-recovery-attach-selected-store
                                        *physical-recovery-state* *physical-receive-store*)))
                        (setf *physical-recovery-state*
                              (physical-recovery-write-control candidate 2 *last-replay-lsn* *next-xid*)))
                      (multiple-value-bind (source retired-owners)
                          (sync-replication-new-source-incarnation :defer-notifications t)
                        (declare (ignore source))
                        (setf obsolete retired-owners))
                      (setf finished t)
                      target)
                 (unless finished (setf *physical-recovery-failed-p* t)))))))))))

(defun physical-follow-autostart ()
  "Launch admitted startup workers, using no network receipt for managed or unattached state."
  (sb-thread:with-mutex (*physical-follow-command-lock*)
    (check-physical-recovery-worker-start)
    (when (probe-file (physical-follow-config-path))
      (let ((config (physical-follow-read-config)))
        (when (or (getf *physical-recovery-state* :standard-follow-managed-p)
                  (physical-follow-unattached-p config)
                  (physical-follow-controller-enabled-p config))
          (unless (and (recovery-in-progress-p) *physical-receive-store*)
            (error "native follow configuration requires streaming recovery"))
          (unless *physical-follow-runtime*
            (if (or (getf *physical-recovery-state* :standard-follow-managed-p)
                    (physical-follow-unattached-p config))
                (physical-follow-launch-replay-only config)
                (physical-follow-launch config))))))))
