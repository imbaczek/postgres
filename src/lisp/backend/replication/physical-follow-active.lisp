;;;; Check active receive and replay state against the same durable prefix.

(in-package #:pg)

(defun physical-follow-pending-recovery-position (base binding control)
  "Match durable recovery provenance, required pair and XID to the witness.
Return whether the history reference is the saved old or proposed post state;
reject any other state.
Pending control must also match the witnessed resource, FPW and logical facts exactly."
  (let* ((witness (getf binding :recovery))
         (required (getf binding :required))
         (before (getf binding :before))
         (after (getf binding :after))
         (old (list (getf witness :history-target) (getf witness :history-digest)))
         (new (if (equal before after) old (list (eighth after) (ninth after))))
         (current (list (getf control :history-target) (getf control :history-digest))))
    (unless (and (eql 2 (getf control :phase)) (eql 3 (getf control :control-version))
                 (= (getf control :system-id) (getf base :system-id) (first before))
                 (= (getf control :timeline) (getf base :timeline) (second before))
                 (= (getf control :manifest-digest) (getf base :manifest-digest) (nth 9 before))
                 (= (getf control :checkpoint) (getf base :checkpoint) (getf witness :checkpoint))
                 (equal (getf base :cluster-identity) (getf witness :cluster-identity))
                 (equal required (list (getf control :applied)
                                       (getf control :applied-timeline (getf control :timeline))))
                 (eql (getf control :next-xid) (getf witness :observed-next-xid))
                 (equal (getf control :resource-fact) (getf witness :resource-fact))
                 (equal (getf control :fpw-fact) (getf witness :fpw-fact))
                 (equal (getf control :logical-fact) (getf witness :logical-fact)))
      (error "pending follow differs from durable recovery provenance or progress"))
    (cond ((equal current old) :before)
          ((equal current new) :after)
          (t (error "pending follow has an unrelated recovery history reference")))))

(defun physical-follow-copy-replay-candidate (store)
  "Copy STORE for read-only validation without owning its streams or lock.
The copy shares STORE's mutex and may be latched failed independently. The
caller must keep STORE quiescent and protect its retained root while it is read."
  (let ((candidate (copy-physical-store store)))
    (setf (physical-store-stream candidate) nil
          (physical-store-lock-stream candidate) nil)
    candidate))

(defun physical-follow-check-active-control (store base binding control)
  "Check immutable recovery identity and monotone durable recovery progress.
Compare the witnessed fact to current control at their respective frontiers."
  (let* ((after (getf binding :after)) (witness (getf binding :recovery))
                                       (required (list (getf control :applied)
                                                       (getf control :applied-timeline (getf control :timeline)))))
    (unless (and (eql 2 (getf control :phase)) (eql 3 (getf control :control-version))
                 (= (getf control :system-id) (getf base :system-id) (first after))
                 (= (getf control :timeline) (getf base :timeline) (second after))
                 (= (getf control :manifest-digest) (getf base :manifest-digest) (nth 9 after))
                 (= (getf control :checkpoint) (getf base :checkpoint) (getf witness :checkpoint))
                 (equal (getf base :cluster-identity) (getf witness :cluster-identity))
                 (equal (list (getf control :history-target) (getf control :history-digest))
                        (list (eighth after) (ninth after)))
                 (<= (first (getf binding :required)) (first required))
                 (<= (getf witness :observed-next-xid) (getf control :next-xid)))
      (error "active follow differs from durable recovery provenance or progress"))
    (physical-recovery-control-frontier
     (list :required-applied (first (getf binding :required))
           :required-timeline (second (getf binding :required))
           :required-resource-fact (getf witness :resource-fact)
           :required-fpw-fact (getf witness :fpw-fact)
           :source-fpw-fact (getf control :fpw-fact)
           :required-logical-fact (getf witness :logical-fact)
           :source-logical-fact (getf control :logical-fact)
           :source-resource-fact (getf control :resource-fact)
           :replay-timeline (second required))
     (first required))
    (dolist (pair (list required (getf binding :required) (getf binding :applied)))
      (physical-recovery-check-store-point store (first pair) (second pair)))
    required))

(defun physical-follow-active-prefix-digest (store cursor index)
  "Derive a saved boundary digest from the spool or checked retained root.
This preserves proof of the saved anchor and floor after spool compaction."
  (when (<= (physical-store-floor-lsn store) cursor)
    (return-from physical-follow-active-prefix-digest (physical-store-prefix-digest store cursor)))
  (unless index (error "active follow lacks retained proof of an older boundary"))
  (when (= cursor (physical-store-base-lsn store))
    (return-from physical-follow-active-prefix-digest #xCBF29CE484222325))
  (dolist (entry (getf index :entries))
    (let ((metadata (third entry)))
      (when (<= (getf metadata :start) cursor (getf metadata :end))
        (multiple-value-bind (actual bytes)
            (physical-retained-extent-decode
             (physical-retained-object-read (physical-store-retained-directory store)
                                            :extent (first entry) +physical-retained-image-limit+))
          (let ((digest (physical-retained-extent-scan
                         actual bytes (physical-store-retained-history store) cursor)))
            (when digest (return-from physical-follow-active-prefix-digest digest)))))))
  (error "active follow retained root omits a saved boundary"))

(defun physical-follow-check-active-receive (store base binding)
  "Check the exact saved receive selection and any later retained prefix.
A different child selection needs a new binding. Same-timeline receipt may
advance beyond the saved cursor. Check the anchor and floor digests even when
compaction has moved them into retained extents."
  (let* ((saved-tuple (getf binding :after))
         (saved (apply #'physical-receive-control-from-fields saved-tuple))
         (current (physical-store-control-snapshot store))
         (anchor (getf binding :anchor))
         (cursor (getf anchor :receive-lsn)))
    (unless (and (physical-receive-control-same-identity-p saved current)
                 (= (getf base :end) (physical-receive-control-base current))
                 (<= (physical-receive-control-flush saved) (physical-receive-control-flush current))
                 (<= (physical-receive-control-floor saved) (physical-receive-control-floor current))
                 (or (/= (physical-receive-control-floor saved) (physical-receive-control-floor current))
                     (= (physical-receive-control-floor-digest saved) (physical-receive-control-floor-digest current))))
      (error "active follow receive identity, selection or floor regressed"))
    (physical-follow-check-source-history store (nth-value 0 (physical-follow-anchor-check anchor)))
    (when (and (member (physical-follow-anchor-kind anchor) '(:descendant :retained-timeline))
               (equal (getf binding :before) saved-tuple))
      (unless (<= (physical-receive-control-flush current)
                  (nth-value 1 (physical-follow-anchor-check anchor)))
        (error "active parent receipt crossed its unselected child fork")))
    (when (physical-store-selection store)
      (unless (equalp (physical-store-selection store)
                      (physical-store-load-history-selection store (physical-receive-control-history-target current) (physical-receive-control-history-digest current)))
        (error "active follow in-memory history differs from its durable selection")))
    (physical-store-validate-prefix store)
    (when (or (> (physical-receive-control-floor current) (physical-receive-control-base current)) (physical-receive-control-root saved))
      (unless (physical-store-retained-root store)
        (error "active follow lost its retained root")))
    (let ((index
            (when (physical-store-retained-root store)
              (physical-store-check-retained-identity store)
              (let ((index (physical-retained-inventory-load
                            (physical-store-retained-directory store) (physical-store-retained-root store)
                            (physical-store-retained-identity store) (physical-store-retained-history store))))
                (physical-store-check-retained-coverage store (getf index :entries))
                index))))
      (unless (and (= (getf anchor :receive-digest)
                      (physical-follow-active-prefix-digest store cursor index))
                   (= (physical-receive-control-floor-digest saved)
                      (physical-follow-active-prefix-digest store (physical-receive-control-floor saved) index)))
        (error "active follow lost its source-verified prefix or saved floor"))
      (values current index))))

(defun physical-follow-check-current-restartpoint (store base old)
  (multiple-value-bind (metadata catalog prefix digest) (physical-restartpoint-read base)
    (declare (ignore catalog prefix))
    (let ((token (when metadata (list (getf metadata :lsn) digest))))
      (when old
        (unless (and token (<= (first old) (first token))
                     (or (/= (first old) (first token)) (equal old token)))
          (error "active follow restartpoint regressed or changed at its saved boundary")))
      (when (> (physical-store-floor-lsn store) (getf base :end))
        (unless (and metadata
                     (<= (physical-store-floor-lsn store) (getf metadata :lsn)))
          (error "active follow compaction lacks a usable durable restartpoint")))
      (values metadata token))))

(defun physical-follow-map-active-prefix (store index function start &optional policy)
  "Map retained WAL from the base to the current floor, then the spool.
The caller supplies the checked current inventory, validates the whole spool
before this mapper runs, and keeps the root protected.
The archived prefix can be scanned in full because its floor is at or before
the policy-checked usable restartpoint seed; a base seed has floor at base.
The store validates its whole spool before callbacks stop at a policy fence."
  (unless (= start (physical-store-base-lsn store))
    (error "active historical scan must start at the verified base"))
  (when (> (physical-store-floor-lsn store) start)
    (unless index (error "active historical replay lacks retained WAL"))
    (dolist (entry (getf index :entries))
      (multiple-value-bind (metadata bytes)
          (physical-retained-extent-decode
           (physical-retained-object-read (physical-store-retained-directory store)
                                          :extent (first entry) +physical-retained-image-limit+))
        (physical-retained-extent-scan metadata bytes (physical-store-retained-history store)
                                       nil function))))
  (physical-recovery-map-permitted-records store function :start-lsn (physical-store-floor-lsn store) :policy policy))

(defun physical-follow-scan-current-state (candidate base applied required control index minimum &optional policy)
  "Check applied, required and seed positions, then scan their semantic history.
A fixed policy bounds spool callbacks, while full durable validation still runs.
Return the scan disposition; it is not a numeric reconciliation success value."
  (setf base (copy-tree base)
        (getf base :required-applied) (first required)
        (getf base :required-timeline) (second required)
        (getf base :required-resource-fact) (copy-tree (getf control :resource-fact))
        (getf base :required-fpw-fact) (physical-fpw-copy-fact (getf control :fpw-fact))
        (getf base :required-logical-fact) (physical-logical-copy-fact (getf control :logical-fact)))
  (physical-recovery-check-store-point candidate (first applied) (second applied))
  (multiple-value-bind (metadata token)
      (physical-follow-check-current-restartpoint candidate base minimum)
    (let* ((applied (max (first applied) (first required)
                         (if metadata
                             (getf metadata :lsn) (getf base :end))))
           (pair (list applied (physical-store-prefix-timeline candidate applied)))
           (seed (physical-follow-replay-seed candidate base pair token)))
      (when (getf policy :target)
        (dolist (point (list pair required (list (physical-replay-seed-start seed) (physical-replay-seed-timeline seed))))
          (physical-recovery-policy-check-pair point (getf policy :history))))
      (if (< (first required) (physical-replay-seed-start seed))
          (physical-follow-scan-replay-from-seed
           candidate base pair required (getf control :next-xid)
           (make-physical-replay-seed
            :start (getf base :end) :timeline (getf base :timeline) :next-xid (getf base :next-xid)
            :checkpoint (copy-tree (getf base :source-checkpoint))
            :reservation (copy-tree (getf base :source-reservation))
            :resource-fact (copy-tree (getf base :base-source-resource-fact))
            :fpw-fact (physical-fpw-copy-fact (getf base :base-source-fpw-fact))
            :logical-fact (physical-logical-copy-fact (getf base :base-source-logical-fact)))
           (lambda (function start) (physical-follow-map-active-prefix candidate index function start policy))
           t (list (physical-replay-seed-start seed) (physical-replay-seed-timeline seed)
                   (physical-replay-seed-next-xid seed) (physical-replay-seed-resource-fact seed)
                   (physical-replay-seed-fpw-fact seed) (physical-replay-seed-logical-fact seed)) policy)
          (physical-follow-scan-replay-from-seed
           candidate base pair required (getf control :next-xid) seed
           (lambda (function start)
             (physical-recovery-map-permitted-records candidate function :start-lsn start :policy policy))
           t nil policy)))))

(defun physical-follow-call-with-receive-root (store function)
  "Call FUNCTION with a reader lease on STORE's retained root when present.
The caller must keep the selected store and root stable while acquiring it."
  (if (physical-store-retained-root store)
      (call-with-physical-retained-root-reader
       function (physical-store-retained-owner store) (physical-store-retained-directory store)
       (physical-store-retained-identity store) (physical-store-retained-root store))
      (funcall function)))

(defun physical-follow-copy-checked-store (store)
  "Check live, complete input and retained control under the store mutex.
Return a private read-only candidate; the caller keeps input and root stable."
  (sb-thread:with-mutex ((physical-store-mutex store))
    (physical-store-check-live store)
    (physical-store-check-complete-input store)
    (physical-store-read-retained-control store (physical-store-control-snapshot store))
    (physical-follow-copy-replay-candidate store)))

(defun physical-follow-check-active-state (store verified-base config &key (policy (getf *physical-recovery-state* :timeline-policy)))
  "Validate an active binding without publication, redo or source contact.
The caller must exclude concurrent recovery, reload and receive changes. This
function copies a read-only candidate, holds a root reader lease when needed,
and rechecks durable witnesses and the receive tuple after the scan. Startup
and receiver launch call this before admitting a bound configuration.  The
result includes the scan disposition and does not alter replay exhaustion."
  (physical-follow-check-config config)
  (unless (and (member (length config) '(5 6)) (eq :active (getf (fifth config) :phase))
               (equal config (physical-follow-read-config)))
    (error "active follow config is absent, pending or changed"))
  (labels ((validate ()
             (let* ((binding (fifth config))
                    (control (physical-recovery-read-control *pgdata*))
                    (candidate
                      (physical-follow-copy-checked-store store)))
               (multiple-value-bind (snapshot index)
                   (physical-follow-check-active-receive candidate verified-base binding)
                 (let ((required (physical-follow-check-active-control candidate verified-base binding control)))
                   (physical-follow-check-history-files candidate binding)
                   (let ((result (physical-follow-scan-current-state
                                  candidate verified-base (getf binding :applied) required control index
                                  (getf (getf binding :recovery) :restartpoint) policy)))
                     (unless (and (equal control (physical-recovery-read-control *pgdata*))
                                  (equal config (physical-follow-read-config)))
                       (error "active follow durable witnesses changed during validation"))
                     (sb-thread:with-mutex ((physical-store-mutex store))
                       (unless (physical-receive-control-equal-p snapshot (physical-store-control-snapshot store))
                         (error "active follow receive state changed during validation"))
                       (physical-store-read-retained-control store snapshot))
                     result))))))
    (physical-follow-call-with-receive-root store #'validate)))
