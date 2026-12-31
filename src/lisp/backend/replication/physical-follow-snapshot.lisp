;;;; Capture checked source and recovery facts for native follow transitions.

(in-package #:pg)

(defun physical-follow-overlap-bytes-under-lock (store base index cursor)
  "Reconstruct bytes from the start of the segment containing CURSOR - 1 to CURSOR.
Use the base or checked retained floor prefix and durable spool records. The
caller holds the store mutex and protects the root. The caller hashes these
bytes independently of the carried receive digest."
  (let* ((size +wal-segment-size+) (segment (floor (1- cursor) size))
                                   (start (* segment size)) (length (- cursor start))
                                   (floor (physical-store-floor-lsn store))
                                   (prefix (make-array length :element-type '(unsigned-byte 8)))
                                   (covered 0))
    (unless (and (plusp cursor) (<= floor cursor (physical-store-flushed-lsn store)))
      (error "follow overlap is outside retained receipt"))
    (when (= segment (floor (1- floor) size))
      (let ((anchor
              (if (= floor (getf base :end))
                  (physical-recovery-read-base-overlap base *pgdata*)
                  (let ((entry (car (last (getf index :entries)))))
                    (unless (and entry (= floor (getf (third entry) :end)))
                      (error "follow overlap lacks its checked floor prefix"))
                    (nth-value 1
                               (physical-retained-extent-decode
                                (physical-retained-object-read
                                 (physical-store-retained-directory store)
                                 :extent (first entry) +physical-retained-image-limit+)))))))
        (setf covered (- floor start))
        (unless (= covered (length anchor)) (error "follow floor overlap has the wrong length"))
        (replace prefix anchor)))
    (let ((digest
            (nth-value 1
                       (physical-store-validate-prefix
                        store :digest-cursor cursor
                        :on-record
                        (lambda (record raw)
                          (when (and (= segment (floor (wal-record-start record) size))
                                     (<= (wal-record-end record) cursor))
                            (unless (= covered (- (wal-record-start record) start))
                              (error "follow overlap is not contiguous"))
                            (replace prefix raw :start1 covered)
                            (incf covered (length raw))))))))
      (unless (and digest (= covered length)) (error "follow overlap lacks an exact boundary")))
    prefix))

(defun physical-follow-controller-index (store)
  (when (physical-store-retained-root store)
    (let ((index (physical-retained-inventory-load
                  (physical-store-retained-directory store) (physical-store-retained-root store)
                  (physical-store-retained-identity store) (physical-store-retained-history store))))
      (physical-store-check-retained-coverage store (getf index :entries))
      index)))

(defun physical-follow-controller-snapshot (view)
  "Capture a checked snapshot under a root lease. The caller owns command and
reload exclusion and live-operation quiescence."
  (physical-follow-call-with-receive-root
   *physical-receive-store* (lambda () (physical-follow-controller-snapshot-under-lease view))))

(defun physical-follow-check-unbound-state (store base applied &key (policy (getf *physical-recovery-state* :timeline-policy)))
  "Validate an unbound receive store and replay prefix against the verified base.
The caller excludes mutation; the scan protects retained data with a root lease.
The returned semantic scan disposition does not update replay exhaustion."
  (physical-follow-call-with-receive-root
   store
   (lambda ()
     (let* ((candidate (physical-follow-copy-checked-store store))
            (snapshot (physical-store-control-snapshot candidate))
            (control (physical-recovery-read-control *pgdata*))
            (required (list (getf control :applied)
                            (getf control :applied-timeline (getf control :timeline)))))
       (unless (and (= (physical-receive-control-system-id snapshot) (getf base :system-id))
                    (= (physical-receive-control-timeline snapshot) (getf base :timeline))
                    (= (physical-receive-control-base snapshot) (getf base :end))
                    (= (physical-receive-control-manifest-digest snapshot) (getf base :manifest-digest)))
         (error "current receiver differs from its immutable base"))
       (physical-store-validate-prefix candidate)
       (physical-follow-scan-current-state
        candidate base applied required control (physical-follow-controller-index candidate) nil policy)))))

(defun physical-follow-controller-check-current (config)
  "Validate the current recovery and receive state before restoring its receiver.
The caller excludes concurrent mutation and protects the selected store."
  (let ((base (physical-recovery-verify-base-state)))
    (if (fifth config)
        (physical-follow-check-active-state *physical-receive-store* base config)
        (physical-follow-check-unbound-state
         *physical-receive-store* base
         (list *last-replay-lsn* (physical-recovery-replay-timeline))))))

(defun physical-follow-archive-receipt-enabled-p (config)
  (let ((restore (startup-restore-command)))
    (and restore (plusp (length restore))
         (eq :receive (getf (physical-follow-launch-decision config) :action)))))

(defun physical-follow-launch-replay-only (config &optional (generation *physical-follow-desired*) configured-p)
  "Start replay and any local archive receipt for reconciled disabled state.
An unattached, accepted bootstrap or active binding may be used; the saved
configuration, base and receive proof are checked before workers start. The
accepted binding and source owner remain intact. Enabled, preparing, pending
and primary cleanup-only states are rejected.
The caller holds the command mutex outside admission; validation also takes
reload exclusion and live-operation quiescence."
  (check-physical-recovery-worker-start)
  (physical-follow-check-config config)
  (unless (and (not (physical-follow-cleanup-only-p config))
               (not (physical-follow-controller-enabled-p config))
               (not (getf (physical-follow-controller-state config) :preparing))
               (or (null (fifth config)) (eq :active (getf (fifth config) :phase)))
               (recovery-in-progress-p) *physical-receive-store*
               (eql 2 (getf *physical-recovery-state* :phase))
               (zerop *live-operation-depth*)
               (sb-thread:holding-mutex-p *physical-follow-command-lock*))
    (error "replay-only launch requires reconciled disabled streaming recovery"))
  (sb-thread:with-mutex (*reload-run-lock*)
    (with-live-operation-quiescence
      (unless (equal config (physical-follow-read-config))
        (error "follow configuration changed before replay-only launch"))
      (physical-follow-check-unowned-bootstrap-base config (physical-recovery-verify-base-state))
      (physical-follow-controller-check-current config)))
  (if (physical-follow-archive-receipt-enabled-p config)
      (physical-follow-launch-workers config :archive-only nil generation configured-p)
      (physical-follow-launch-workers config nil)))

(define-condition physical-follow-route-unavailable (error)
  ((reason :initarg :reason :reader physical-follow-route-reason))
  (:report (lambda (condition stream)
             (format stream "native follow route is unavailable: ~a"
                     (physical-follow-route-reason condition)))))

(defun physical-follow-controller-snapshot-under-lease (view)
  "Capture the receive, replay and durable recovery witnesses under root protection.
The receive timeline can differ from the applied replay timeline.  A retained
proof kind is included in the saved receiver coordinates.
Copy the durable resource fact into the recovery witness when present."
  (let* ((base (physical-recovery-verify-base-state))
         (control (physical-recovery-read-control *pgdata*))
         (store (physical-follow-copy-checked-store *physical-receive-store*))
         (before (physical-store-control-snapshot store))
         (flush (physical-receive-control-flush before))
         (applied (list *last-replay-lsn* (physical-recovery-replay-timeline)))
         (required (list (getf control :applied)
                         (getf control :applied-timeline (getf control :timeline))))
         (limit (if (= (getf view :source) (getf view :parent))
                    flush (getf view :fork)))
         (cursor (if (eq :retained-timeline (getf view :proof-kind))
                     flush (min flush limit)))
         (index (physical-follow-controller-index store))
         (coordinates nil))
    (unless (and (eql 2 (getf control :phase)) (eql 3 (getf control :control-version)))
      (error "follow transition requires current streaming recovery control"))
    (unless (= (physical-store-selected-timeline store) (getf view :parent))
      (error "receive selection changed during source discovery"))
    (sb-thread:with-mutex ((physical-store-mutex store))
      (when (getf view :fixed-policy)
        (let ((local-history (physical-store-retained-history store))
              (flush (physical-store-flushed-lsn store)))
          (physical-store-check-follow-frontier store applied local-history flush :applied t)
          (physical-store-check-follow-frontier store required local-history flush)
          (when (or (> (max (physical-store-floor-lsn store) (first applied) (first required)) limit)
                    (and (eq :retained-timeline (getf view :proof-kind)) (> flush limit)))
            (error 'physical-follow-route-unavailable :reason :source-history-exhausted))))
      (physical-follow-check-source-history store (getf view :history))
      (physical-store-check-follow-frontier store applied (getf view :history) limit :applied t)
      (physical-store-check-follow-frontier store required (getf view :history) limit)
      (unless (<= (physical-store-floor-lsn store) cursor) (error "source fork precedes receive floor"))
      (setf coordinates
            (list :version 1 :system-id (getf base :system-id)
                  :base-timeline (getf base :timeline) :base (getf base :end)
                  :manifest-digest (getf base :manifest-digest)
                  :source-timeline (getf view :source) :receive-timeline (getf view :parent)
                  :receive-lsn cursor :receive-digest (physical-store-prefix-digest-under-lock store cursor)
                  :overlap-start (* (floor (1- cursor) +wal-segment-size+) +wal-segment-size+)
                  :overlap-digest
                  (physical-store-update-digest
                   #xCBF29CE484222325 (physical-follow-overlap-bytes-under-lock store base index cursor)))))
    (when (eq :retained-timeline (getf view :proof-kind))
      (setf coordinates (physical-follow-request-copy (append '(:kind :retained-timeline) coordinates))))
    (multiple-value-bind (metadata catalog prefix digest) (physical-restartpoint-read base)
      (declare (ignore catalog prefix))
      (list :base base :before before :applied applied :required required :coordinates coordinates
            :recovery (physical-follow-recovery-witness (list :phase 2 :cluster-identity (getf base :cluster-identity)
                                                              :checkpoint (getf base :checkpoint) :observed-next-xid (getf control :next-xid)
                                                              :history-target (getf control :history-target)
                                                              :history-digest (getf control :history-digest)
                                                              :restartpoint (when metadata (list (getf metadata :lsn) digest))) control)))))

(defun physical-follow-controller-plan (snapshot anchor view)
  "Build a binding; same-timeline and retained follow keep the receive state.
A retained binding carries no child history and cannot pass its fork."
  (let* ((before (getf snapshot :before))
         (fork (getf view :fork))
         (after
           (if (or (member (physical-follow-anchor-kind anchor) '(:same-timeline :retained-timeline))
                   (< (physical-receive-control-flush before) fork))
               before
               (sb-thread:with-mutex ((physical-store-mutex *physical-receive-store*))
                 (physical-store-control-snapshot
                  (physical-store-follow-candidate
                   *physical-receive-store* before (getf snapshot :applied) (getf snapshot :required)
                   (getf view :child) (getf view :child-history)
                   (coerce (getf anchor :eor-octets) '(vector (unsigned-byte 8))))))))
         (binding (list :version 1 :phase :pending :anchor anchor
                        :child-history (getf view :child-history)
                        :before (physical-receive-control-to-tuple before)
                        :after (physical-receive-control-to-tuple after)
                        :applied (getf snapshot :applied) :required (getf snapshot :required)
                        :recovery (getf snapshot :recovery))))
    (physical-follow-binding-check binding)
    binding))

(defun physical-follow-controller-source-view (client &optional (policy (getf *physical-recovery-state* :timeline-policy)) observer)
  "Check source identity and history against the captured policy and local lineage.
Return a non-attach decision when the source cannot serve the selected route;
fetch child history only for a descendant attachment.  After identity and
source history validation, OBSERVER records the timeline before route selection."
  (multiple-value-bind (system-id source) (physical-follow-client-identity client)
    (let* ((local-history
             (with-live-operation
               (unless (= system-id (getf *physical-recovery-state* :system-id))
                 (physical-follow-reject "follow target has a different system identifier"))
               (sb-thread:with-mutex ((physical-store-mutex *physical-receive-store*))
                 (physical-store-retained-history *physical-receive-store*))))
           (parent (timeline-history-entry-timeline (first local-history))))
      (when (and (null (getf policy :target)) (< source parent))
        (error "follow target timeline precedes the receive selection"))
      (let* ((text (if (= source 1) (string->bytes "")
                       (sb-ext:with-timeout 10 (pg-client-native-history client source))))
             (history (timeline-check-lineage (timeline-parse-history source (bytes->string text))))
             (view (progn
                     (when observer (funcall observer source system-id))
                     (physical-follow-policy-selection policy local-history history))))
        (unless (eq :attach (getf view :action))
          (return-from physical-follow-controller-source-view view))
        (setf (getf view :history-text) (bytes->string text))
        (when (getf policy :target) (setf (getf view :fixed-policy) policy))
        (when (eq :descendant (getf view :proof-kind))
          (let* ((child (getf view :child))
                 (child-text (if (= child source) text
                                 (sb-ext:with-timeout 10 (pg-client-native-history client child)))))
            (unless (physical-store-history-extends-p
                     (timeline-check-lineage (timeline-parse-history child (bytes->string child-text))) history)
              (error "follow child history differs from source ancestry"))
            (setf (getf view :child-history) (bytes->string child-text))))
        view))))

(defun physical-follow-current-retirement (config base)
  "Copy the current source identity for later asynchronous retirement."
  (when (physical-follow-no-source-p config)
    (return-from physical-follow-current-retirement nil))
  (let* ((binding (fifth config))
         (request
           (if binding
               (physical-follow-anchor-request (getf binding :anchor))
               (list :version 1 :system-id (getf base :system-id)
                     :source-timeline (getf base :timeline) :base (getf base :end)
                     :manifest-digest (getf base :manifest-digest)))))
    (physical-follow-cleanup-with-owner
     (list :kind (if binding :follow :bootstrap) :host (second config) :port (third config)
           :pin (fourth config) :request request)
     (getf (physical-follow-controller-state config) :source))))

(defun physical-follow-unattached-config-for-base (base)
  "Create a no-source standby configuration retaining the unowned base pin."
  (physical-follow-check-config
   (list 1 nil nil nil nil
         (list :version 1 :enabled nil :preparing nil :cleanup nil
               :mode :standby-unattached
               :unowned-bootstrap (physical-follow-unowned-bootstrap-from-base base)))))

(defun physical-follow-promotion-base ()
  "Check base provenance while the manifest and recovery control still exist.
This also runs after child commit, before recovery artifacts are removed."
  (physical-follow-read-base-provenance))

(defun physical-follow-promotion-cleanup-config ()
  "Build the post-promotion cleanup image before retiring base provenance.
The caller must save it durably before removing recovery artifacts. Remote
retirement may finish later. Preserve the unowned bootstrap reference even after
base provenance is removed; it does not identify a cleanup endpoint."
  (let* ((base (unless (probe-file (physical-follow-config-path))
                 (physical-follow-promotion-base)))
         (config (if base (physical-follow-unattached-config-for-base base)
                     (physical-follow-read-config)))
         (state (physical-follow-remember-config-timeline config)))
    (when (physical-follow-cleanup-only-p config)
      (return-from physical-follow-promotion-cleanup-config config))
    (when (or (getf state :preparing) (eq :pending (getf (fifth config) :phase)))
      (error "promotion requires a reconciled follow configuration"))
    (when (and (not base)
               (or (not (fifth config)) (getf state :unowned-bootstrap)))
      (setf base (physical-follow-promotion-base)))
    (physical-follow-check-unowned-bootstrap-base config base)
    (let ((retired (physical-follow-current-retirement config base)))
      (setf (getf state :enabled) nil)
      (when retired
        (setf state (physical-follow-enqueue-cleanup state retired))))
    (remf state :mode)
    (remf state :source)
    (remf state :public-slot)
    (physical-follow-check-config (list 1 nil nil nil nil state))))
