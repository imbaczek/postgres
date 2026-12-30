;;;; Cold reconstruction of pending promotion; writer admission remains closed.
(in-package #:pg)

(defun physical-promotion-check-cold-context ()
  "Require owned PGDATA and cold storage under command/reload quiescence."
  (unless (and *postmaster-data-lock* (open-stream-p *postmaster-data-lock*)
               (postmaster-pid-owned-p)
               (equal (truename *pgdata*) *postmaster-pid-directory*)
               (zerop *live-operation-depth*) (zerop *n-backends*)
               (sb-thread:holding-mutex-p *physical-follow-command-lock*)
               (sb-thread:holding-mutex-p *reload-run-lock*)
               (not (sb-thread:holding-mutex-p *physical-restartpoint-start-lock*))
               (eq *live-operation-quiescence-owner-thread* sb-thread:*current-thread*)
               (not *live-operation-drain-open*)
               (not *wal-ready*) (not *wal-output-stream*) (not *catalog*)
               (not *clog-stream*) (zerop (hash-table-count *relation-streams*))
               (not *physical-recovery-state*) (not *physical-receive-store*)
               (not *physical-recovery-failed-p*) (not *physical-follow-runtime*)
               (not *physical-restartpoint-worker*) (not *physical-shutdown-state*)
               (not (shutdown-in-progress-p)) (not *swank-listener-enabled-p*))
    (error "pending reconstruction requires a cold process owning PGDATA and exclusion")))

;;; Pending reconstruction keeps its own copy of the selected generation's
;;; membership, including unknown coverage when that optional field is absent.

(defun physical-promotion-reconstruct-pending-state (manifest control snapshot namespace)
  "Reconstruct observed pending state from verified MANIFEST, CONTROL, D SNAPSHOT
and NAMESPACE, reading the actual selected restartpoint generation R.
The caller supplies ownership, locks and independent provenance checks. This
returns observations without installing state or granting admission."
  (let ((state (copy-list manifest)))
    (loop for (key value) on control by #'cddr do (setf (getf state key) value))
    ;; The pending control's next XID belongs to the selected generation.
    ;; Keep the manifest XID paired with the original checkpoint for base scans.
    (setf (getf state :base-source-checkpoint) (copy-tree snapshot)
          (getf state :base-next-xid) (getf manifest :next-xid)
          (getf state :wal-namespace) namespace
          (getf state :required-applied) (getf control :applied)
          (getf state :required-timeline) (getf control :applied-timeline (getf control :timeline))
          (getf state :replay-timeline) (getf control :applied-timeline (getf control :timeline))
          (getf state :observed-next-xid) (getf control :next-xid))
    (multiple-value-bind (metadata catalog prefix generation) (physical-restartpoint-read state)
      (declare (ignore catalog))
      (unless (and metadata prefix (eql 4 (getf metadata :version))
                   (eql generation (getf control :promotion-generation))
                   (= (getf metadata :lsn) (getf control :applied))
                   (= (getf metadata :next-xid) (getf control :next-xid)))
        (error "pending promotion lost its exact selected generation"))
      (setf (getf state :wal-prefix-lsn) (getf metadata :lsn)
            (getf state :wal-prefix-bytes) prefix
            (getf state :outcome-max-time) (getf metadata :outcome-max-time)
            (getf state :source-checkpoint) (copy-tree (getf metadata :source-checkpoint))
            (getf state :source-reservation) (copy-list (getf metadata :source-reservation))
            (getf state :source-xids) (copy-tree (getf metadata :source-xids)))
      (let ((fact (physical-promotion-frozen-resource-fact control metadata)))
        (when fact
          (setf (getf state :source-resource-fact) (copy-tree fact)
                (getf state :required-resource-fact) fact)))
      (let ((fact (physical-promotion-frozen-fpw-fact control metadata)))
        (setf (getf state :source-fpw-fact) (physical-fpw-copy-fact fact)
              (getf state :required-fpw-fact) fact))
      (let ((fact (physical-promotion-frozen-logical-fact control metadata)))
        (when fact
          (setf (getf state :source-logical-fact) (physical-logical-copy-fact fact)
                (getf state :required-logical-fact) fact)))
      (let ((fact (physical-logical-base-fact
                   manifest snapshot (physical-recovery-resource-history nil manifest))))
        (when fact (setf (getf state :base-source-logical-fact) fact)))
      (physical-promotion-check-pending-retained control metadata)
      (physical-promotion-timeline-floor state)
      (values state metadata prefix generation))))

(defun physical-promotion-read-pending-state ()
  "Read provenance and exact selected generation before opening or restoring storage.
Check the frozen namespace floor and reject collisions with observed IDs, even
for legacy pending state that has no saved floor.
Restore frozen source facts after checking them against the selected generation.
Reconstruct base logical evidence separately from the immutable manifest and
checkpoint. Cold retry also retains saved FPW policy, including OFF or legacy
absence."
  (physical-recovery-check-required-marker)
  (let ((control (physical-recovery-read-control *pgdata*)))
    (unless (and (eql 4 (getf control :control-version)) (eql 3 (getf control :phase)))
      (error "pending reconstruction requires v4 phase 3"))
    (multiple-value-bind (manifest digest) (recovery-read-manifest *pgdata*)
      (recovery-check-manifest-schema manifest)
      (unless (and (= digest (getf control :manifest-digest))
                   (= (getf manifest :system-id) (getf control :system-id)
                      (physical-store-update-digest #xCBF29CE484222325
                                                    (string->bytes (getf manifest :cluster-identity))))
                   (= (getf manifest :timeline) (getf control :timeline))
                   (= (getf manifest :checkpoint) (getf control :checkpoint)))
        (error "pending promotion differs from immutable base provenance"))
      (physical-recovery-check-streaming-base manifest control)
      (multiple-value-bind (checkpoint durable snapshot insertion checkpoint-timeline namespace metadata)
          (wal-read-control-fields)
        (unless (and (= checkpoint (getf manifest :checkpoint)) (= durable (getf manifest :end))
                     (= insertion checkpoint-timeline (getf manifest :timeline))
                     (eq namespace (getf control :promotion-source-namespace))
                     (eql (getf manifest :checksum-intent)
                          (if (getf metadata :page-checksum-version) 1 0))
                     (= (physical-manifest-checkpoint-start manifest)
                        (wal-checkpoint-record-start checkpoint snapshot)))
          (error "pending promotion base WAL control changed"))
        (physical-promotion-reconstruct-pending-state manifest control snapshot namespace)))))

(defun physical-promotion-open-pending-store (state &key on-open)
  "Verify acknowledged files, then own the spool without creating or trimming.

Use the verified pending base identity and the recovery retained archive."

  (let* ((directory (physical-recovery-spool-directory))
         (probe (%make-physical-store :directory directory :system-id (getf state :system-id)
                                      :timeline (getf state :timeline)
                                      :retained-identity (physical-recovery-retained-identity state)
                                      :retained-directory-value (physical-recovery-retained-directory))))
    (wal-namespace-file-stat (physical-store-path probe "receive.control"))
    (wal-namespace-file-stat (physical-store-path probe "receive.lock"))
    (physical-store-load-control probe)
    (unless (= (physical-store-base-lsn probe) (getf state :end))
      (error "pending receive base differs"))
    (physical-recovery-check-history-reference probe (getf state :history-target) (getf state :history-digest))
    (if (physical-store-selection probe)
        (dolist (entry (physical-store-history-segment-entries probe)) (wal-namespace-file-stat (third entry)))
        (let ((floor (physical-store-floor-lsn probe)) (flush (physical-store-flushed-lsn probe)))
          (when (< floor flush)
            (loop with first = (floor floor +wal-segment-size+)
                  for segment from first to (floor (1- flush) +wal-segment-size+)
                  for stat = (wal-namespace-file-stat (physical-store-segment-path probe segment) t)
                  unless (or stat (= segment first)) do (error "missing acknowledged pending segment")))))
    ;; Forward ON-OPEN so the caller can capture the validated store before
    ;; the opener returns and take responsibility for its later cleanup.
    (physical-store-open directory (getf state :system-id) (getf state :timeline)
                         :discard-tail nil :create-lock nil
                         :retained-identity (physical-recovery-retained-identity state)
                         :retained-directory (physical-recovery-retained-directory)
                         :on-open on-open)))

(defun physical-promotion-validate-cold-state
    (state metadata prefix generation store
     &optional (artifact-checker #'physical-promotion-wal-plan) slot-parent register-retained)
  "Use the live publisher's proof checker without installing candidate globals.
SLOT-PARENT, if supplied, is the original named directory paired with its held
root FD. The caller retains the pair for the slot inventory. A cold resume
requests REGISTER-RETAINED. Run file preflight before the single full root
scan and ownership handoff, still before restoring the catalog. An import
inspection checks the same files without changing global owner state."
  (let ((*physical-recovery-state* state) (*physical-receive-store* store)
                                          (*last-replay-lsn* (getf state :applied)) (*next-xid* (getf state :next-xid))
                                          (*wal-segment-namespace* (getf state :wal-namespace))
                                          (*wal-insert-timeline* (getf state :timeline))
                                          (*wal-checkpoint-timeline* (getf state :timeline)))
    (flet ((check-files ()
             (funcall artifact-checker state prefix :allow-uninstalled t)
             (physical-recovery-check-base-forks
              (list :files (getf metadata :forks)) (make-hash-table :test #'eql))))
      (physical-promotion-check-pending state metadata prefix generation
                                        :allow-history t :slot-parent slot-parent
                                        :check-files #'check-files :register-retained register-retained))))

(defun physical-promotion-restore-cold-state (state store)
  "Restore only the selected restartpoint; never redo or publish ordinary progress.
The caller establishes cold storage and quiescence. Rotate local WAL identity,
which rejects pending CLOG debt, before installing the selected state."
  (wal-replace-storage-incarnation)
  (setf *physical-recovery-state* state *physical-receive-store* store
        *wal-segment-namespace* (getf state :wal-namespace)
        *wal-insert-timeline* (getf state :timeline)
        *wal-checkpoint-timeline* (getf state :timeline)
        *wal-checkpoint-lsn* (getf state :checkpoint)
        *wal-durable-lsn* (getf state :end) *wal-end-lsn* (getf state :end)
        *wal-checkpoint-snapshot* (copy-list (getf state :source-checkpoint))
        *last-replay-lsn* (getf state :applied) *next-xid* (getf state :next-xid)
        *xid-batch-end* *next-xid* *active-xids* nil *wal-ready* t *wal-poisoned* nil
        (getf *physical-recovery-state* :receive-lsn) (physical-store-flushed-lsn store))
  (multiple-value-bind (metadata catalog prefix generation) (physical-restartpoint-read state)
    (declare (ignore catalog prefix generation))
    (setf (getf *physical-recovery-state* :timeline-policy)
          (physical-promotion-pending-timeline-policy state metadata store)))
  (physical-restartpoint-prepare-storage store)
  (clog-open-read-only)
  (physical-recovery-check-live-files)
  (catalog-refresh-oldest-relfrozenxid))

(defun physical-promotion-resume-pending (&key (artifact-checker #'physical-promotion-wal-plan)
                                            (publisher #'physical-promotion-publish-wal))
  "Reconstruct a cold phase-3 process from its exact saved recovery proof.
Validate identity, generation, receive progress and child artifacts before catalog
restoration. Restore any selected pending archive owner before restoring the
catalog. A missing root or object stops reconstruction before mutation.
The default callbacks finish only history/EOR publication and retain
recovery exclusion. Normal startup supplies the checkpoint artifact checker and
child completion publisher instead. ARTIFACT-CHECKER receives STATE, PREFIX and
:ALLOW-UNINSTALLED T under restartpoint-start and history locks. The zero-argument
PUBLISHER runs after those locks are released, still under caller-owned command
and reload quiescence. Successful resources remain owned. On failure, fence the
process and close resources opened here. Retry in a fresh process rather than
reuse partially restored state."
  (physical-promotion-check-cold-context)
  (let ((store nil) (finished nil))
    (unwind-protect
         (progn
           (sb-thread:with-mutex (*physical-restartpoint-start-lock*)
             (sb-thread:with-mutex (*timeline-history-lock*)
               (multiple-value-bind (state metadata prefix generation) (physical-promotion-read-pending-state)
                 (physical-promotion-open-pending-store state :on-open (lambda (opened) (setf store opened)))
                 (physical-promotion-validate-cold-state state metadata prefix generation store artifact-checker nil t)
                 (when (and (startup-primary-wal-archive-enabled-p)
                            (wal-namespace-file-stat
                             (timeline-history-path (getf state :promotion-child) *pgdata*) t))
                   (physical-promotion-stage-archive-partial state prefix))
                 (physical-promotion-test-point :before-pending-restore)
                 (physical-promotion-restore-cold-state state store)
                 (physical-promotion-test-point :after-pending-restore))))
           (unless (wal-namespace-file-stat
                    (timeline-history-path (getf *physical-recovery-state* :promotion-child) *pgdata*) t)
             (physical-promotion-install-prefix))
           (prog1 (funcall publisher) (setf finished t)))
      (unless finished
        (setf *physical-recovery-failed-p* t)
        ;; Keep the store close and global cleanup reachable even if an earlier
        ;; close exits.  ON-OPEN captures STORE before a successful open returns.
        (unwind-protect
             (when *clog-stream* (ignore-errors (close *clog-stream*)))
          (unwind-protect
               (when store (physical-store-close store))
            (setf *clog-stream* nil *physical-receive-store* nil)))))))
