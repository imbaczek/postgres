;;;; Bind logical shutdown to a live stream and its exact slot claim.

(in-package #:pg)

(defstruct (logical-shutdown-owner
            (:constructor make-logical-shutdown-owner
                (slot name claim backend system-id timeline namespace incarnation database plugin)))
  ;; Capture the exact slot claim and source epoch while holding the WAL lock.
  ;; Later checks reject a replacement slot, claimant, timeline or storage instance.
  (slot nil :read-only t) (name nil :read-only t) (claim nil :read-only t)
  (backend nil :read-only t) (system-id nil :read-only t) (timeline nil :read-only t)
  (namespace nil :read-only t) (incarnation nil :read-only t)
  (database nil :read-only t) (plugin nil :read-only t))

(defun logical-shutdown-validate-owner-under-lock (owner &key allow-departed)
  "Validate OWNER under the WAL lock and return its slot and active status.
ALLOW-DEPARTED accepts a fully released claim for cleanup checks."
  (wal-check-healthy)
  (let ((slot (logical-shutdown-owner-slot owner)))
    (unless (and *wal-ready* (not (recovery-in-progress-p))
                 (= (logical-shutdown-owner-system-id owner) (catalog-system-identifier))
                 (= (logical-shutdown-owner-timeline owner) *wal-insert-timeline*)
                 (eq (logical-shutdown-owner-namespace owner) *wal-segment-namespace*)
                 (eq (logical-shutdown-owner-incarnation owner) *wal-storage-incarnation*)
                 (eq slot (gethash (logical-shutdown-owner-name owner) *wal-replication-slots*))
                 (wal-logical-slot-p slot)
                 (not (wal-replication-slot-drop-claim slot))
                 (not (wal-replication-slot-creation-failed-p slot))
                 (string= (logical-shutdown-owner-name owner) (wal-replication-slot-name slot))
                 (string= (logical-shutdown-owner-plugin owner) (wal-replication-slot-plugin slot))
                 (= (logical-shutdown-owner-database owner) (wal-replication-slot-database-oid slot))
                 (eq :reserved (wal-replication-slot-wal-status slot)))
      (error "logical shutdown sender lost its slot or storage identity"))
    (let ((active (and (eq (logical-shutdown-owner-claim owner) (wal-replication-slot-active-owner slot))
                       (eq (logical-shutdown-owner-backend owner) (wal-replication-slot-active-owner-backend slot)))))
      (unless (or active
                  (and allow-departed
                       (null (wal-replication-slot-active-owner slot))
                       (null (wal-replication-slot-active-owner-backend slot))))
        (error "logical shutdown sender lost its active slot claim"))
      (values slot active))))

(defun wal-sender-stream-logical-ready (slot)
  "Capture the slot claim under WAL, then publish it under the sender state lock."
  (when *wal-sender-stream-token*
    (with-live-operation
      (let ((owner
              (sb-thread:with-mutex (*wal-lock*)
                (unless (and *wal-logical-slot-owner*
                             (eq *wal-logical-slot-owner* (wal-replication-slot-active-owner slot))
                             (eq *backend* (wal-replication-slot-active-owner-backend slot)))
                  (error "logical sender does not own its slot"))
                (let ((owner (make-logical-shutdown-owner
                              slot (copy-seq (wal-replication-slot-name slot))
                              *wal-logical-slot-owner* *backend*
                              (catalog-system-identifier) *wal-insert-timeline*
                              *wal-segment-namespace* *wal-storage-incarnation*
                              (wal-replication-slot-database-oid slot)
                              (copy-seq (wal-replication-slot-plugin slot)))))
                  (logical-shutdown-validate-owner-under-lock owner)
                  owner))))
        (call-with-wal-sender-state-lock
         (lambda ()
           (when *wal-sender-shutdown-plan*
             (ereport-fatal "57P01" "WAL sender is stopping"))
           (let ((token *wal-sender-stream-token*))
             (unless (and (wal-sender-stream-current-p token)
                          (eq :logical (wal-sender-stream-token-kind token))
                          (eq :starting (wal-sender-stream-token-state token))
                          (sb-thread:with-mutex (*wal-sender-lock*)
                            (wal-sender-current-under-lock-p (wal-sender-stream-token-registration token))))
               (error "logical sender does not own its stream"))
             (setf (wal-sender-stream-token-owner token) owner
                   (wal-sender-stream-token-state token) :ready)))))))
  slot)

(defun wal-sender-stream-logical-leaving (slot claim)
  "Mark the frozen stream as cleaning up before its exact slot claim is released.
A departure without an earlier acknowledgement is an abandoned drain."
  (when *wal-sender-stream-token*
    (call-with-wal-sender-state-lock
     (lambda ()
       (let* ((token *wal-sender-stream-token*)
              (owner (and (wal-sender-stream-token-p token)
                          (wal-sender-stream-token-owner token)))
              (plan *wal-sender-shutdown-plan*))
         (when (and plan (wal-sender-stream-current-p token)
                    (eq :logical (wal-sender-stream-token-kind token))
                    (logical-shutdown-owner-p owner)
                    (eq slot (logical-shutdown-owner-slot owner))
                    (eq claim (logical-shutdown-owner-claim owner))
                    (member token (wal-sender-shutdown-plan-tokens plan) :test #'eq)
                    (sb-thread:with-mutex (*wal-sender-lock*)
                      (wal-sender-current-under-lock-p (wal-sender-stream-token-registration token))))
           (setf (wal-sender-stream-token-state token) :cleanup
                 (wal-sender-stream-token-stopped-p token) t)
           (unless (eq :acknowledged (wal-sender-stream-token-outcome token))
             (setf (wal-sender-stream-token-outcome token) :abandoned)))))))
  (values))
