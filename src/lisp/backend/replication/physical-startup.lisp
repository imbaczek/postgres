;;;; Choose the startup role, approve its timeline and open verified recovery storage.

(in-package #:pg)

(defun physical-bootstrap-standby-control-p ()
  "Return true when existing recovery control requires ordinary standby preparation.
Malformed control is an error, not permission to fall back to primary startup."
  (member (getf (physical-recovery-read-control *pgdata* :missing-ok t) :phase) '(0 1 2)))

(defun physical-recovery-prepare-timeline-policy (state goal)
  "Resolve the startup policy against the checked prospective receive selection.
A pending candidate can supply numeric target history before its publication."
  (if (= 2 (getf state :phase))
      (physical-follow-call-with-startup-candidate
       state (lambda (store)
               (multiple-value-bind (metadata catalog prefix digest) (physical-restartpoint-read state)
                 (declare (ignore catalog prefix digest))
                 (physical-recovery-resolve-timeline-policy state store metadata goal))))
      (physical-recovery-resolve-timeline-policy state nil nil goal)))

(defun archive-recovery-prepare-plan (state signal-mode managed)
  "Bind targeted recovery to a fresh backup or its own previous attempt.
A missing signal or changed selector must never turn a stopped recovery
into unrestricted standby replay. The requested action can change."
  (let ((saved (getf state :archive-plan))
        (target (startup-recovery-target)))
    (unless (eq signal-mode :archive)
      (when (or saved target)
        (error "targeted recovery requires recovery.signal without standby.signal"))
      (return-from archive-recovery-prepare-plan nil))
    (unless target (error "recovery.signal requires a recovery target"))
    (recovery-target-check-coverage target (getf state :base-source-checkpoint))
    (when (or managed (and (not saved) (= 2 (getf state :phase))))
      (error "targeted recovery requires a fresh native backup"))
    (when (and (eq (recovery-target-kind target) :lsn)
               (< (recovery-target-value target) (getf state :end)))
      (error "recovery target precedes backup consistency"))
    (if saved
        (let ((previous (archive-recovery-plan-target saved))
              (copy (copy-archive-recovery-plan saved)))
          (unless (and (eq (recovery-target-kind target) (recovery-target-kind previous))
                       (equal (recovery-target-value target) (recovery-target-value previous))
                       (eq (recovery-target-inclusive-p target) (recovery-target-inclusive-p previous))
                       (eql (recovery-target-timeline target) (recovery-target-timeline previous)))
            (error "recovery target differs from durable recovery control"))
          (setf (archive-recovery-plan-target copy) target)
          copy)
        (make-archive-recovery-plan :target target))))

(defun physical-recovery-prepare-with-namespace (&key signal-mode (timeline-goal :latest))
  "Verify the base and reconcile saved follow state before ordinary startup.
Resolve policy before active or unbound admission, then re-resolve after pending
reconciliation and compare protected fields. Install the original policy object.
Publish dirty recovery control before installing state and allowing redo."
  (physical-recovery-check-required-marker)
  (physical-follow-startup-owner-check)
  (let ((manifest (physical-recovery-verify-base-with-namespace)))
    (let* ((managed (physical-follow-standard-management-p manifest signal-mode))
           (plan (archive-recovery-prepare-plan manifest signal-mode managed))
           ;; The archive receiver pins its own ancestry before receipt.
           (goal (if plan :latest timeline-goal))
           (policy (physical-recovery-prepare-timeline-policy manifest goal))
           (config (physical-follow-prepare-startup manifest :policy policy)))
      (when (and plan config (not (physical-follow-unattached-p config)))
        (error "targeted archive recovery cannot use a saved follow source"))
      (setf manifest (physical-recovery-verify-base-with-namespace))
      (let ((checked (physical-recovery-prepare-timeline-policy manifest goal)))
        (unless (every (lambda (key) (equalp (getf policy key) (getf checked key)))
                       '(:target :startup-anchor :original-required :original-observed-next-xid
                         :startup-seed :history))
          (error "follow startup reconciliation changed the recovery timeline policy")))
      (when plan (setf (getf manifest :archive-plan) plan))
      (setf (getf manifest :follow-startup-config) config
            (getf manifest :standard-follow-managed-p) managed
            (getf manifest :timeline-policy) policy)
      (setf *physical-recovery-state*
            (physical-recovery-write-control
             manifest (getf manifest :phase) (getf manifest :end)
             (getf manifest :observed-next-xid))))))

(defun physical-recovery-prepare (&key (signal-mode (physical-recovery-read-signal-mode)) (timeline-goal :latest))
  "Select the base WAL namespace while verifying immutable provenance.
A nonpending standby cannot fall back to primary startup when validation fails."
  (multiple-value-bind (checkpoint durable snapshot insertion checkpoint-timeline namespace)
      (wal-read-control-fields)
    (declare (ignore checkpoint durable snapshot))
    (let ((*wal-segment-namespace* namespace)
          (*wal-insert-timeline* insertion)
          (*wal-checkpoint-timeline* checkpoint-timeline))
      (physical-recovery-prepare-with-namespace :signal-mode signal-mode :timeline-goal timeline-goal)
      (setf (getf *physical-recovery-state* :wal-namespace) namespace))))

(defun physical-bootstrap-check-startup ()
  "Choose recovery or primary startup before listeners or ordinary storage setup.
Recovery artifacts without recovery control are an error: pending control is
retired last, so their presence cannot safely select primary startup. Nonpending
standby control requires recovery validation. A pending request is reconciled
against parent or committed child control. Return :PRIMARY-READY when pending
completion already initialized storage. Invalid proof is an error. Resolve the
active timeline goal before recovery preparation or redo."
  (logical-slot-copy-check-startup)
  (let ((signal-mode (physical-recovery-read-signal-mode))
        (timeline-goal (startup-recovery-timeline-goal)))
    (when (and (not (wal-namespace-file-stat (physical-recovery-control-path) t))
               (or signal-mode
                   (wal-namespace-file-stat (merge-pathnames "recovery.required" *pgdata*) t)
                   (wal-namespace-file-stat (merge-pathnames "physical-backup.manifest" *pgdata*) t)
                   (and (wal-namespace-file-stat (physical-follow-config-path) t)
                        (not (physical-follow-cleanup-only-p (physical-follow-read-config))))
                   (wal-namespace-file-stat (merge-pathnames "physical-restartpoint.control" *pgdata*) t)))
      (error "recovery metadata is incomplete: recovery control is missing"))
    (cond
      ((physical-bootstrap-standby-control-p) (physical-recovery-prepare :signal-mode signal-mode :timeline-goal timeline-goal) (values))
      ((physical-promotion-startup-primary-p) (values))
      ((physical-promotion-startup-pending-p) :primary-ready)
      (t
       (if (or (probe-file (merge-pathnames "recovery.required" *pgdata*))
               (probe-file (merge-pathnames "physical-backup.manifest" *pgdata*))
               (probe-file (merge-pathnames "physical-recovery.control" *pgdata*)))
           (physical-recovery-prepare :signal-mode signal-mode :timeline-goal timeline-goal)
           (when (recovery-in-progress-p)
             (error "cannot clear recovery role by removing its metadata")))
       (values)))))

(defun physical-recovery-open-storage ()
  "Open verified recovery after follow startup admission. In phase 2, attach the
receive store and redo its retained prefix before loading slots and serving SQL.
A saved binding must have been reconciled and admitted before this point.
Restore a missing empty base directory only after the backup is verified; missing
listed relation forks still fail validation. The caller supplies startup
exclusion; reject pending page and CLOG debt and rotate local WAL identity before
installing the recovery store."
  (require-primary-wal-writer-retired)
  (wal-require-no-pending-storage)
  (unless (recovery-in-progress-p) (error "physical recovery image was not verified"))
  (physical-follow-check-startup-admission *physical-recovery-state*)
  ;; Cold resources make every relation stream cached during this initialization
  ;; part of its cleanup scope under the caller's startup exclusion.
  (unless (and (not *catalog*) (not *clog-stream*) (not *physical-receive-store*)
               (not *wal-output-stream*) (not *wal-ready*)
               (zerop (hash-table-count *relation-streams*)))
    (error "recovery storage requires cold resources"))
  (let ((namespace (getf *physical-recovery-state* :wal-namespace))
        (store nil) (finished nil))
    (unless (eq namespace :timeline)
      (error "physical recovery requires a timeline-qualified WAL namespace"))
    (wal-require-qualified-segment-names)
    (unwind-protect
         (progn
           (wal-replace-storage-incarnation)
           (wal-ensure-directory-durable (merge-pathnames "base/" *pgdata*))
           (let ((streaming (= 2 (getf *physical-recovery-state* :phase))))
             (setf (getf *physical-recovery-state* :replay-timeline) (getf *physical-recovery-state* :timeline)
                   *wal-segment-namespace* namespace
                   *wal-insert-timeline* (getf *physical-recovery-state* :timeline)
                   *wal-checkpoint-timeline* (getf *physical-recovery-state* :timeline)
                   *wal-checkpoint-snapshot* (copy-tree (getf *physical-recovery-state* :source-checkpoint))
                   *wal-checkpoint-lsn* (getf *physical-recovery-state* :checkpoint)
                   *wal-durable-lsn* (getf *physical-recovery-state* :end)
                   *wal-end-lsn* *wal-durable-lsn*
                   *last-replay-lsn* *wal-durable-lsn*
                   *wal-ready* t
                   *wal-poisoned* nil
                   *next-xid* (getf *physical-recovery-state* :next-xid)
                   *xid-batch-end* *next-xid*
                   *active-xids* nil
                   *catalog* (load-catalog))
             (when streaming
               ;; Capture the validated store before its opener returns so this
               ;; scope can close it if later initialization exits.
               (physical-recovery-open-receive-store :on-open (lambda (opened) (setf store opened)))
               (setf *physical-receive-store* store)
               (unless (= (physical-store-base-lsn *physical-receive-store*)
                          (getf *physical-recovery-state* :end))
                 (error "streaming receive base differs from verified backup"))
               (setf *physical-recovery-state*
                     (physical-recovery-attach-selected-store *physical-recovery-state* *physical-receive-store*)
                     (getf *physical-recovery-state* :receive-lsn)
                     (physical-store-flushed-lsn *physical-receive-store*))
               (unless (<= (getf *physical-recovery-state* :required-applied)
                           (physical-store-flushed-lsn *physical-receive-store*))
                 (error "streaming receive spool lost previously applied WAL"))
               (when (getf *physical-recovery-state* :archive-plan)
                 (archive-recovery-check-receipt store (getf *physical-recovery-state* :archive-plan)))
               (physical-recovery-publish-selected-history *physical-receive-store*)
               (multiple-value-bind (start required-clog-reset)
                   (physical-restartpoint-prepare-storage *physical-receive-store* :allow-clog-reset t)
                 (clog-init)
                 (let ((*physical-replay-restarting-p* t)
                       (*wal-recovery-required-clog-reset* required-clog-reset))
                   (physical-replay-from start))
                 (when (and required-clog-reset (< *last-replay-lsn* required-clog-reset))
                   (error "truncated pg_xact requires replay of its durable CLOG reset")))
               (physical-recovery-check-required-pair *physical-receive-store*)
               (unless (<= (getf *physical-recovery-state* :observed-next-xid) *next-xid*)
                 (error "streaming redo did not restore its observed XID visibility floor"))
               (physical-recovery-check-live-files)
               (physical-recovery-save-progress *last-replay-lsn* *next-xid*))
             (unless streaming
               (clog-open-read-only))
             (if streaming
                 (logical-slot-restore-standby-inventory store)
                 (wal-load-replication-slots))
             (catalog-refresh-oldest-relfrozenxid))
           (setf finished t))
      (unless finished
        ;; Leave partial recovery state fenced until restart.  Defer
        ;; queued interrupts while nested cleanup keeps each later close reachable
        ;; even when an earlier close exits.
        (sb-sys:without-interrupts
          (setf *physical-recovery-failed-p* t)
          (unwind-protect
               (smgr-close-all)
            (unwind-protect
                 (when *clog-stream* (close *clog-stream*))
              (setf *clog-stream* nil)
              (unwind-protect
                   (when store (physical-store-close store))
                (setf *physical-receive-store* nil))))))))
  (values))
