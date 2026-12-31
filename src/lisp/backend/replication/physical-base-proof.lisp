;;;; Verify base identity, control and replay boundaries in the selected WAL namespace.

(in-package #:pg)

;; CONTROL must be decoded from the actual root or saved original recovery
;; control file, not reconstructed from the manifest.  This core checks
;; neither the required marker nor the exact directory namespace.  Its caller
;; must establish those separately before using the result to authorize recovery.
(defun physical-recovery-verify-base-control-with-namespace (control)
  "Verify base provenance in the selected namespace without publishing control.
Return the reconstructed state and durable control; do not install runtime state.
Derive immutable base facts from the checkpoint and any validated logical anchor.
Keep them separate from control's later required facts.
Retain a copy of the base checkpoint for later prefix scans. Require copied checksum intent to agree with its verified base control."
  ;; Pending control must never fall through the ordinary phase rewrite/redo path.
  ;; A later milestone will verify and reconcile this exact generation before SQL.
  (when (= 3 (getf control :phase))
    (error "pending native promotion requires reconciliation before startup"))
  (multiple-value-bind (manifest digest) (recovery-read-manifest *pgdata*)
    (recovery-check-manifest-schema manifest)
    (unless (and (= (getf control :system-id) (getf manifest :system-id))
                 (= (getf control :timeline) (getf manifest :timeline))
                 (= (getf control :checkpoint) (getf manifest :checkpoint))
                 (or (zerop (getf control :phase))
                     (= (getf control :manifest-digest) digest)))
      (error "physical recovery control does not match its base provenance"))
    (cond
      ((= 2 (getf control :phase))
       (physical-recovery-check-streaming-base manifest control))
      (t
       (recovery-check-manifest-files manifest *pgdata*)
       (recovery-check-image-metadata-facts manifest *pgdata*)
       (unless (and (= (getf control :applied) (getf manifest :end))
                    (= (getf control :next-xid)
                       (getf manifest :next-xid)))
         (error "physical recovery control does not match its immutable base image"))))
    (multiple-value-bind (checkpoint durable snapshot insertion checkpoint-timeline namespace metadata)
        (wal-read-control-fields)
      (declare (ignore namespace))
      (unless (eql (getf manifest :checksum-intent)
                   (if (getf metadata :page-checksum-version) 1 0))
        (error "recovery checksum intent differs from its base control"))
      (wal-require-supported-timelines insertion checkpoint-timeline)
      (unless (and (= insertion checkpoint-timeline (getf manifest :timeline))
                   (eql checkpoint (getf manifest :checkpoint))
                   (eql durable (getf manifest :end))
                   (= (physical-manifest-checkpoint-start manifest)
                      (wal-checkpoint-record-start checkpoint snapshot)))
        (error "base checkpoint control differs from manifest"))
      (physical-recovery-check-checkpoint-resources snapshot metadata)
      (setf (getf manifest :source-checkpoint) snapshot
            (getf manifest :outcome-max-time) (getf snapshot :outcome-max-time)
            (getf manifest :base-source-checkpoint) (copy-tree snapshot)))
    (when (getf (getf manifest :source-checkpoint) :resource-parameters)
      (setf (getf manifest :source-resource-fact)
            (wal-copy-control-resource-fields (getf manifest :source-checkpoint))
            (getf manifest :base-source-resource-fact)
            (wal-copy-control-resource-fields (getf manifest :source-checkpoint))))
    (when (getf control :resource-fact)
      (setf (getf manifest :required-resource-fact)
            (wal-copy-control-resource-fields (getf control :resource-fact))))
    (let* ((snapshot (getf manifest :source-checkpoint))
           (fact (physical-fpw-fact-from-state
                  (wal-fpw-state-from-checkpoint snapshot (make-symbol "FPW-BASE"))
                  (getf manifest :end) (getf manifest :timeline))))
      (when fact
        (setf (getf manifest :source-fpw-fact) (physical-fpw-copy-fact fact)
              (getf manifest :base-source-fpw-fact) (physical-fpw-copy-fact fact))))
    (when (getf control :fpw-fact)
      (setf (getf manifest :required-fpw-fact) (physical-fpw-copy-fact (getf control :fpw-fact))))
    (let ((fact (physical-logical-base-fact
                 manifest (getf manifest :source-checkpoint)
                 (physical-recovery-resource-history nil manifest))))
      (when fact
        (setf (getf manifest :source-logical-fact) (physical-logical-copy-fact fact)
              (getf manifest :base-source-logical-fact) (physical-logical-copy-fact fact))))
    (when (getf control :logical-fact)
      (setf (getf manifest :required-logical-fact) (physical-logical-copy-fact (getf control :logical-fact))))
    (setf (getf manifest :source-reservation) (physical-recovery-initial-reservation manifest))
    (when (getf control :archive-plan)
      (setf (getf manifest :archive-plan) (getf control :archive-plan)))
    (setf (getf manifest :manifest-digest) digest
          (getf manifest :phase) (if (= 2 (getf control :phase)) 2 1)
          (getf manifest :required-applied) (getf control :applied)
          (getf manifest :required-timeline) (getf control :applied-timeline (getf control :timeline))
          (getf manifest :replay-timeline) (getf manifest :timeline)
          (getf manifest :history-target) (getf control :history-target)
          (getf manifest :history-digest) (getf control :history-digest)
          (getf manifest :observed-next-xid) (getf control :next-xid)
          (getf manifest :previous-db-state) (getf control :db-state)
          (getf manifest :previous-state-time) (getf control :state-time))
    (values manifest control)))

;; Ordinary recovery checks the marker before reading the root control.  For a
;; non-streaming base it also checks the exact image directory contents.
(defun physical-recovery-verify-base-with-namespace ()
  "Verify the real root control and base without publishing recovery state."
  (physical-recovery-check-required-marker)
  (let ((control (physical-recovery-read-control *pgdata*)))
    (multiple-value-bind (manifest checked-control)
        (physical-recovery-verify-base-control-with-namespace control)
      (unless (= 2 (getf checked-control :phase))
        (recovery-check-image-directories manifest *pgdata*))
      (values manifest checked-control))))

(defun physical-recovery-verify-base-state ()
  "Read the WAL namespace and verify the base without changing recovery state."
  (multiple-value-bind (checkpoint durable snapshot insertion checkpoint-timeline namespace)
      (wal-read-control-fields)
    (declare (ignore checkpoint durable snapshot))
    (let ((*wal-segment-namespace* namespace)
          (*wal-insert-timeline* insertion)
          (*wal-checkpoint-timeline* checkpoint-timeline))
      (multiple-value-bind (state control) (physical-recovery-verify-base-with-namespace)
        (setf (getf state :wal-namespace) namespace)
        (values state control)))))
