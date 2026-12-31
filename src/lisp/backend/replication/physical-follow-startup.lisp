;;;; Prepare the startup candidate and validate recovery admission.

(in-package #:pg)

(defun physical-follow-startup-owner-check ()
  "Check owned cold PGDATA before accepting a bound follow configuration."
  (when (probe-file (physical-follow-config-path))
    (let ((config (physical-follow-read-config)))
      (unless (= 4 (length config))
        (unless (and *postmaster-data-lock* (postmaster-pid-owned-p)
                     (not *wal-ready*) (not *physical-receive-store*)
                     (not *physical-follow-runtime*) (not *physical-restartpoint-worker*)
                     (zerop *live-operation-depth*))
          (error "bound follow startup requires owned cold PGDATA"))
        (when (physical-follow-cleanup-only-p config)
          (error "cleanup-only metadata cannot select standby recovery")))
      config)))

(defun physical-follow-call-with-startup-candidate (base function)
  "Call FUNCTION with the strictly checked prospective pending store, if any.
Use the offline store when no pending selection exists. This permits numeric
policy resolution before child history is published.  The
pending check holds command and reload exclusion, quiescence and a root lease.
The candidate owns no streams; the original offline store closes on unwind."
  (physical-follow-call-with-offline-store
   base
   (lambda (store)
     (let ((config (when (probe-file (physical-follow-config-path))
                     (physical-follow-read-config))))
       (if (and (fifth config) (eq :pending (getf (fifth config) :phase)))
           (sb-thread:with-mutex (*physical-follow-command-lock*)
             (sb-thread:with-mutex (*reload-run-lock*)
               (with-live-operation-quiescence
                 (physical-follow-call-with-receive-root
                  store
                  (lambda ()
                    (let ((candidate (physical-follow-check-pending-state store base config)))
                      (funcall function candidate)))))))
           (funcall function store))))))

(defun physical-follow-prepare-startup (base &key (policy (getf base :timeline-policy)))
  "Under cold PGDATA ownership, queue unfinished preparation and reconcile pending
state before validating an active binding. For an unattached standby, validate
the unowned base reference and unbound store before recovery control publication
or redo.
The resolved policy bounds active and unbound admission.  Pending reconciliation
uses strict candidate proof; protect the store and retained root."
  (when (probe-file (physical-follow-config-path))
    (let ((config (physical-follow-read-config)))
      (when (= 4 (length config)) (return-from physical-follow-prepare-startup config))
      (physical-follow-check-unowned-bootstrap-base config base)
      (sb-thread:with-mutex (*physical-follow-command-lock*)
        (sb-thread:with-mutex (*reload-run-lock*)
          (with-live-operation-quiescence
            (physical-follow-call-with-offline-store
             base
             (lambda (store)
               (when (physical-follow-unattached-p config)
                 (physical-follow-check-unbound-state
                  store base (list (getf base :required-applied)
                                   (getf base :required-timeline)) :policy policy))
               (when (getf (physical-follow-controller-state config) :preparing)
                 (when (fifth config)
                   (physical-follow-check-active-state store base config :policy policy))
                 (let ((next (physical-follow-abandon-preparation-config config)))
                   (physical-follow-save-config next)
                   (unless (equal next (physical-follow-read-config))
                     (error "startup preparation-abort readback differs"))
                   (setf config next)))
               (when (and (fifth config) (eq :pending (getf (fifth config) :phase)))
                 (setf config (physical-follow-reconcile-pending-store store base config)))
               (when (fifth config)
                 (physical-follow-check-active-state store base config :policy policy))
               config))))))))

(defun physical-follow-check-startup-admission (state)
  (let ((saved (getf state :follow-startup-config))
        (current (when (probe-file (physical-follow-config-path)) (physical-follow-read-config))))
    (unless (or (equal saved current)
                (and (null saved) current (= 4 (length current))))
      (error "follow configuration changed after startup validation"))
    (when current
      (physical-follow-check-config current)
      (when (or (physical-follow-cleanup-only-p current)
                (getf (physical-follow-controller-state current) :preparing)
                (and (fifth current) (not (eq :active (getf (fifth current) :phase)))))
        (error "follow startup phase was not admitted"))))
  t)
