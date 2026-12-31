;;;; Check and reconcile pending receive roots online and at startup.

(in-package #:pg)

(defun physical-follow-check-pending-state-core (store verified-base config read-config)
  "Validate a saved pending binding against durable recovery and receive state.
Accept only the complete before or after receive snapshot; recovery cannot
advance before receive. Check the restartpoint and scan a disposable candidate
outside the store mutex, then recheck control and config for changes.
The caller must exclude recovery and reload and protect the selected root."
  ;; A relocated reader must bind the held descriptor, name, identity and bytes
  ;; and apply the raw guard on both reads.
  (physical-follow-check-config config)
  (unless (and (member (length config) '(5 6)) (eq :pending (getf (fifth config) :phase))
               (equal config (funcall read-config)))
    (error "pending follow config is absent, active or changed"))
  (let* ((binding (fifth config))
         (before (apply #'physical-receive-control-from-fields (getf binding :before)))
         (after (apply #'physical-receive-control-from-fields (getf binding :after)))
         (control (physical-recovery-read-control *pgdata*))
         (recovery-position (physical-follow-pending-recovery-position verified-base binding control)))
    (multiple-value-bind (candidate position)
        (sb-thread:with-mutex ((physical-store-mutex store))
          (physical-store-check-live store)
          (physical-store-check-complete-input store)
          (let ((current (physical-store-control-snapshot store)))
            (physical-store-read-retained-control store current)
            (cond
              ((physical-receive-control-equal-p current after)
               (values (physical-follow-copy-replay-candidate store) :after))
              ((physical-receive-control-equal-p current before)
               (when (eq recovery-position :after)
                 (error "pending follow recovery history precedes its receive publication"))
               (let ((anchor (getf binding :anchor)))
                 (physical-follow-anchor-check anchor)
                 (values
                  (physical-store-follow-candidate
                   store before (getf binding :applied) (getf binding :required)
                   (physical-receive-control-history-target after) (getf binding :child-history)
                   (coerce (getf anchor :eor-octets) '(vector (unsigned-byte 8))))
                  :before)))
              (t (error "pending follow receive control differs from both saved states")))))
      (physical-follow-validate-candidate-replay candidate verified-base binding)
      (unless (and (equal control (physical-recovery-read-control *pgdata*))
                   (equal config (funcall read-config)))
        (error "pending follow durable witnesses changed during validation"))
      (values candidate position control))))

(defun physical-follow-check-pending-state (store verified-base config)
  "Validate a pending binding against the root config and durable recovery state.
The caller must exclude recovery and reload and protect the selected root."
  ;; Use the root config reader under the caller's existing exclusion and root
  ;; protection.  The core calls it twice to detect a changed binding.
  (physical-follow-check-pending-state-core store verified-base config
                                            #'physical-follow-read-config))

(defun physical-follow-publish-pending-recovery (base binding)
  "Publish the required recovery pair and witnessed XID with the selected history.
Read control back and verify the resulting history and recovery provenance."
  (let* ((state (copy-tree base)) (required (getf binding :required))
                                  (witness (getf binding :recovery)) (after (getf binding :after))
                                  (rewind (not (equal (getf binding :before) after)))
                                  (target (if rewind (eighth after) (getf witness :history-target)))
                                  (digest (if rewind (ninth after) (getf witness :history-digest))))
    (setf (getf state :phase) 2
          (getf state :required-applied) (first required)
          (getf state :required-timeline) (second required)
          (getf state :replay-timeline) (second required)
          (getf state :observed-next-xid) (getf witness :observed-next-xid)
          (getf state :history-target) target (getf state :history-digest) digest)
    (setf (getf state :source-resource-fact) (copy-tree (getf witness :resource-fact))
          (getf state :required-resource-fact) (copy-tree (getf witness :resource-fact))
          (getf state :source-fpw-fact) (physical-fpw-copy-fact (getf witness :fpw-fact))
          (getf state :required-fpw-fact) (physical-fpw-copy-fact (getf witness :fpw-fact))
          (getf state :source-logical-fact) (physical-logical-copy-fact (getf witness :logical-fact))
          (getf state :required-logical-fact) (physical-logical-copy-fact (getf witness :logical-fact)))
    (physical-recovery-write-control state 2 (first required) (getf witness :observed-next-xid))
    (let ((control (physical-recovery-read-control *pgdata*)))
      (physical-follow-pending-recovery-position base binding control)
      (unless (and (eql target (getf control :history-target))
                   (eql digest (getf control :history-digest)))
        (error "pending follow recovery history readback differs"))
      control)))

(defun physical-follow-reconcile-pending-store (store verified-base config)
  "Reconcile a pending binding under caller-owned recovery and reload exclusion.
Protect a retained root with a reader lease. Preflight the candidate and history
before mutation, then publish receive state, history files, recovery control and
active config in order, with readbacks.
A failure after mutation begins latches STORE failed; reopen to resolve durable
state. The active config still needs durable-state validation before admission."
  (labels ((reconcile ()
             (let ((started nil) (finished nil))
               (unwind-protect
                    (multiple-value-bind (candidate position)
                        (physical-follow-check-pending-state store verified-base config)
                      (physical-follow-check-history-files candidate (fifth config))
                      (physical-follow-test-point :after-pending-preflight)
                      (setf started t)
                      (let* ((binding (fifth config))
                             (after (apply #'physical-receive-control-from-fields (getf binding :after)))
                             (anchor (getf binding :anchor)))
                        (if (eq position :before)
                            (physical-store-rewind-select-history
                             store (apply #'physical-receive-control-from-fields (getf binding :before))
                             (getf binding :applied) (getf binding :required)
                             (physical-receive-control-history-target after) (getf binding :child-history)
                             (coerce (getf anchor :eor-octets) '(vector (unsigned-byte 8))))
                            (with-physical-store (store)
                              (physical-store-check-retained-root store)
                              (physical-store-discard-tail store)))
                        (physical-follow-test-point :after-pending-receive)
                        (physical-recovery-publish-selected-history store)
                        (physical-follow-test-point :after-pending-history)
                        (physical-follow-publish-pending-recovery verified-base binding)
                        (physical-follow-test-point :after-pending-recovery)
                        (sb-thread:with-mutex ((physical-store-mutex store))
                          (physical-store-read-retained-control store after))
                        (unless (equal config (physical-follow-read-config))
                          (error "pending follow config changed before activation"))
                        (let ((active (copy-tree config)))
                          (setf (getf (fifth active) :phase) :active)
                          (physical-follow-save-config active)
                          (physical-follow-test-point :after-pending-active)
                          (unless (equal active (physical-follow-read-config))
                            (error "pending follow active config readback differs"))
                          (setf finished t)
                          active)))
                 (when (and started (not finished))
                   (sb-thread:with-mutex ((physical-store-mutex store))
                     (setf (physical-store-failed-p store) t)))))))
    (physical-follow-call-with-receive-root store #'reconcile)))

(defun physical-follow-call-with-offline-store (base function)
  ;; Open the existing receive store for offline work, preserving its unflushed
  ;; tail.  FUNCTION borrows the store for the duration of the call.
  ;; ON-OPEN captures the validated store before open returns.  The opener
  ;; cleans up failures before capture.  This scope closes a captured store on
  ;; return or an error, throw, or interrupt.
  (let ((store nil))
    (unwind-protect
         (progn
           (physical-store-open
            (physical-recovery-spool-directory) (getf base :system-id) (getf base :timeline)
            :start-lsn (getf base :end) :discard-tail nil :create-lock nil
            :retained-identity (physical-recovery-retained-identity base)
            :retained-directory (physical-recovery-retained-directory)
            :on-open (lambda (opened) (setf store opened)))
           (funcall function store))
      (when store (physical-store-close store)))))

(defun physical-follow-reconcile-pending-offline ()
  "Reconcile a saved pending binding privately before storage or workers start.
Require owned PGDATA and exclude reload and live operations. Open and close a
temporary store without contacting the source, running redo or installing runtime
state. An active result still requires startup validation before workers launch."
  ;; Reconcile under command, reload and live-operation exclusion.  The shared
  ;; offline store scope ends before those protections are released.
  (unless (and *postmaster-data-lock* (postmaster-pid-owned-p)
               (zerop *live-operation-depth*) (not *wal-ready*)
               (not *physical-receive-store*) (not *physical-follow-runtime*)
               (not *physical-restartpoint-worker*))
    (error "offline follow reconciliation requires owned PGDATA before storage and workers"))
  (sb-thread:with-mutex (*physical-follow-command-lock*)
    (sb-thread:with-mutex (*reload-run-lock*)
      (with-live-operation-quiescence
        (let ((config (physical-follow-read-config)))
          (unless (and (member (length config) '(5 6)) (eq :pending (getf (fifth config) :phase)))
            (error "offline follow reconciliation requires a saved pending binding"))
          (let ((base (physical-recovery-verify-base-state)))
            (physical-follow-call-with-offline-store
             base (lambda (store) (physical-follow-reconcile-pending-store store base config)))))))))
