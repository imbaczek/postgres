;;;; Copy a quiescent primary under a WAL reservation or a local pin.

(in-package #:pg)

(defun physical-bootstrap-check-export-slot-under-wal-lock (slot name checkpoint-start)
  (unless (sb-thread:holding-mutex-p *wal-lock*)
    (error "native backup export validation requires WAL exclusion"))
  (wal-check-healthy)
  (wal-require-usable-replication-slot slot)
  (unless (and (not (recovery-in-progress-p))
               (eq slot (gethash name *wal-replication-slots*))
               (physical-slot-state-valid-p slot)
               (equal name (wal-replication-slot-name slot))
               (physical-slot-owned-by-backend-p slot *backend*)
               (eq *backend* (wal-replication-slot-active-owner slot))
               (eq *backend* (wal-replication-slot-active-owner-backend slot))
               (eq :reserved (wal-replication-slot-wal-status slot))
               (= (catalog-system-identifier) (wal-replication-slot-system-id slot))
               (eql *wal-insert-timeline* (wal-replication-slot-restart-timeline slot))
               (typep (wal-replication-slot-restart-lsn slot) '(integer 1 18446744073709551615))
               (<= (wal-replication-slot-restart-lsn slot) checkpoint-start *wal-durable-lsn*))
    (wal-invalid-input "native backup export lost its owned WAL reservation"))
  slot)

(defun physical-bootstrap-check-export-slot (slot name checkpoint-start)
  (unless (eq *live-operation-quiescence-owner-thread* sb-thread:*current-thread*)
    (error "physical export validation requires operation quiescence ownership"))
  (sb-thread:with-mutex (*wal-lock*)
    (physical-bootstrap-check-export-slot-under-wal-lock slot name checkpoint-start)))

(defun physical-bootstrap-copy-under-quiescence (target pin-name &key export-slot lease-request)
  "Checkpoint and capture one complete native image while mutation admission is closed.
Check checkpoint resource facts against control before creating the source pin.
Capture the active authentication generation and write its canonical adjuncts
outside the immutable file inventory. New manifests require these adjuncts."
  (unless (eq *live-operation-quiescence-owner-thread* sb-thread:*current-thread*)
    (error "physical base copy requires operation quiescence ownership"))
  ;; An admitted control operation could enable Swank while this caller drains.
  (when *swank-listener-enabled-p*
    (error "gated physical base backup requires the optional Swank listener to be off"))
  (when (or (not (active-xids-empty-p)) *xid-wrap-pending*
            (probe-file (xid-wrap-marker-path)))
    (error "physical base backup requires no active transaction IDs or pending XID wrap"))
  (when (or (and export-slot lease-request)
            (and lease-request (not (equal pin-name (getf lease-request :name)))))
    (wal-invalid-input "physical backup has inconsistent retention owners"))
  (let ((policy (authentication-capture-policy)))
    (wal-checkpoint-core)
    (physical-recovery-check-checkpoint-resources *wal-checkpoint-snapshot* *wal-control-metadata*)
    (let ((pin (unless export-slot
                 (if lease-request (physical-backup-lease-create-pin lease-request)
                     (physical-source-pin-create pin-name)))))
      (when export-slot
        (physical-bootstrap-check-export-slot export-slot pin-name (wal-checkpoint-record-start)))
      ;; Local backup failure retains its private pin for operator inspection.
      ;; Leased copies keep their pin after capture; checked lease retirement removes it.
      ;; Remote export owns a temporary slot and drops it in its outer cleanup.
      (physical-bootstrap-mark-target target)
      (physical-recovery-mark-target target)
      (wal-ensure-directory-durable (merge-pathnames "base/" target))
      (authentication-write-backup-policy policy target)
      (physical-bootstrap-test-point :after-checkpoint target)
      (let* ((checkpoint *wal-checkpoint-lsn*)
             (end *wal-durable-lsn*)
             (system-id (catalog-system-identifier))
             (last-segment (and (plusp end) (concatenate 'string "pg_wal/"
                                                         (file-namestring (wal-segment-path
                                                                           (floor (1- end) +wal-segment-size+))))))
             (files (mapcar (lambda (relative)
                              (physical-bootstrap-copy-file
                               relative target
                               :limit (when (equal relative last-segment)
                                        (1+ (mod (1- end) +wal-segment-size+)))))
                            (physical-bootstrap-inventory)))
             (manifest (list :version 3 :system-id system-id
                             :cluster-identity (catalog-cluster-identity *catalog*) :timeline *wal-insert-timeline*
                             :checkpoint checkpoint :checkpoint-start (wal-checkpoint-record-start checkpoint)
                             :end end :next-xid *next-xid*
                             :source-pin (if export-slot (wal-replication-slot-name export-slot)
                                             (physical-source-pin-name pin)) :files files :auth-policy-required 1
                             :checksum-intent (if (getf *wal-control-metadata* :page-checksum-version) 1 0))))
        (physical-bootstrap-test-point :before-manifest target)
        (let ((image (physical-bootstrap-manifest-image manifest)))
          (when pin
            (physical-source-pin-bind-manifest pin (physical-store-update-digest #xCBF29CE484222325 image)))
          (physical-bootstrap-test-point :after-pin-binding target)
          (wal-atomic-write-bytes (merge-pathnames "physical-backup.manifest" target) image))
        (fsync-directory target)
        (physical-bootstrap-test-point :after-manifest target)
        manifest))))

(defun physical-base-backup (directory pin-name)
  "Create a recovery-required native base image while SQL mutations are quiescent.
Invoke as a direct control form with two literal strings, or outside a live
operation. Idle transactions with assigned XIDs cause refusal; new operations
wait until the copy completes. This initial copy pauses the source for its
duration. Cleanup of any deferred slot recycling runs after reload exclusion and
quiescence end. It is not the final online base-backup protocol."
  (prevent-recovery-primary-operation "native base backup")
  (when *swank-listener-enabled-p*
    (error "gated physical base backup requires the optional Swank listener to be off"))
  (when (plusp *live-operation-depth*)
    (error "physical base backup must start outside a live operation"))
  (unless (wal-valid-replication-slot-name-p pin-name)
    (error "invalid physical base backup pin name"))
  (call-with-invalidated-slot-cleanup
   (lambda ()
     (sb-thread:with-mutex (*reload-run-lock*)
       (with-live-operation-quiescence
         (physical-bootstrap-copy-under-quiescence
          (physical-bootstrap-target directory) pin-name))))))
