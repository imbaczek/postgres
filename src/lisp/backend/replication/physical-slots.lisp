(in-package #:pg)

(defun wal-check-physical-slot-create (name)
  "Check the shared slot namespace and capacity while holding the WAL lock."
  (unless (wal-valid-replication-slot-name-p name)
    (ereport "42602" "invalid replication slot name ~s" name))
  (physical-slot-check-name-under-lock name)
  (when (gethash name *wal-replication-slots*)
    (ereport "42710" "replication slot ~s already exists" name))
  (wal-check-replication-slot-capacity))

(defun physical-slot-publish-create-under-lock (name restart timeline temporary)
  "Create and publish a slot while holding the WAL lock.
If creation may have published state but fails, retain its name and WAL floor
and reject normal use until startup validates the state."
  (wal-check-healthy)
  (wal-check-physical-slot-create name)
  (let ((publication-receipt (list :unpublished))
        (completed nil)
        (system-id (catalog-system-identifier)))
    (multiple-value-bind (lifetime bind-lifetime finish-lifetime)
        (when temporary (physical-slot-make-lifetime-under-lock name system-id publication-receipt))
      (let ((slot (make-wal-replication-slot
                   :name name :kind :physical :system-id system-id
                   :restart-lsn restart :restart-timeline timeline
                   :consistent-lsn nil :confirmed-flush-lsn nil :plugin nil
                   :temporary-p temporary :temporary-owner (when temporary *backend*)
                   :temporary-lifetime lifetime
                   :active-owner (when temporary *backend*)
                   :active-owner-backend (when temporary *backend*)
                   :inactive-since (postgres-current-timestamp)))
            (*physical-slot-lifetime-create* lifetime))
        (when bind-lifetime (funcall bind-lifetime slot))
        (unwind-protect
             (progn
               (setf (gethash name *wal-replication-slots*) slot)
               (wal-create-replication-slot-file slot publication-receipt)
               (when finish-lifetime (funcall finish-lifetime slot t))
               (setf (wal-replication-slot-inactive-since slot) (postgres-current-timestamp)
                     completed t))
          (wal-finish-replication-slot-creation-under-lock slot publication-receipt completed)
          (when finish-lifetime (funcall finish-lifetime slot completed)))
        slot))))

(defun physical-slot-primary-reserve-under-lock ()
  "Reserve the durable checkpoint redo position while holding the WAL lock."
  (let* ((snapshot *wal-checkpoint-snapshot*)
         (restart (getf snapshot :redo))
         (timeline (getf snapshot :timeline *wal-checkpoint-timeline*)))
    (unless (and (typep restart '(integer 1 18446744073709551615))
                 (<= restart *wal-durable-lsn*))
      (error "physical slot reservation requires a durable checkpoint redo position"))
    (values restart timeline)))

(defun physical-slot-standby-reservation-under-store-lock (store)
  "Prove the standby floor from the base or restartpoint under the store lock."
  (check-physical-recovery-work)
  (physical-store-check-live store)
  (let* ((state *physical-recovery-state*)
         (floor (physical-store-floor-lsn store))
         (base (getf state :end))
         (snapshot (physical-store-control-snapshot store)))
    (unless (and (= (physical-store-system-id store) (getf state :system-id)
                    (catalog-system-identifier))
                 (= (physical-store-base-lsn store) base)
                 (= (physical-store-timeline store) (getf state :timeline))
                 (<= base floor *last-replay-lsn* (physical-store-flushed-lsn store)))
      (error "physical slot reservation differs from verified standby storage"))
    (physical-store-read-retained-control store snapshot)
    (if (= floor base)
        (physical-recovery-read-base-overlap state *pgdata*)
        (let* ((metadata (physical-restartpoint-read state))
               (reference (physical-retained-root-current
                           (physical-store-retained-owner store))))
          (unless (and metadata
                       (= floor (getf metadata :lsn))
                       (= (physical-store-floor-digest store) (getf metadata :prefix-digest))
                       (physical-store-retained-root store)
                       (eql reference (physical-store-retained-root store)))
            (error "physical slot reservation lacks a checked restartpoint and retained root"))))
    (values floor (physical-store-prefix-timeline store floor))))

(defun physical-slot-create-standby (name temporary)
  "Reserve a proven recovery floor under admission or owned quiescence.
When a receive store exists, hold its lock before taking the WAL lock; otherwise
verify the base floor before publishing under WAL."
  (physical-slot-check-live-admission)
  (check-physical-recovery-work)
  (let ((store *physical-receive-store*))
    (labels ((publish (restart timeline)
               (sb-sys:without-interrupts
                 (sb-thread:with-mutex (*wal-lock*)
                   (physical-slot-publish-create-under-lock name restart timeline temporary)))))
      (if store
          (sb-thread:with-mutex ((physical-store-mutex store))
            (multiple-value-bind (restart timeline)
                (physical-slot-standby-reservation-under-store-lock store)
              (publish restart timeline)))
          (let ((state *physical-recovery-state*))
            (unless (and (= 1 (getf state :phase))
                         (= *last-replay-lsn* (getf state :end))
                         (= (catalog-system-identifier) (getf state :system-id)))
              (error "physical slot reservation requires a verified base recovery floor"))
            (physical-recovery-read-base-overlap state *pgdata*)
            (publish (getf state :end) (getf state :timeline)))))))

(defun wal-create-physical-replication-slot (name &key immediately-reserve temporary)
  "Create a durable physical slot, optionally reserving WAL and a session owner."
  (when (and temporary (null *backend*))
    (error "temporary physical slot requires a backend owner"))
  (when temporary (physical-slot-check-temporary-creation-admission))
  (sb-thread:with-mutex (*wal-lock*)
    (wal-check-physical-slot-create name))
  (when (and immediately-reserve (not (recovery-in-progress-p))
             (not (typep (getf *wal-checkpoint-snapshot* :redo)
                         '(integer 1 18446744073709551615))))
    (wal-checkpoint))
  (wal-ensure-directory-durable (wal-replication-slot-directory))
  (if (and immediately-reserve (recovery-in-progress-p))
      (physical-slot-create-standby name temporary)
      (sb-sys:without-interrupts
        (sb-thread:with-mutex (*wal-lock*)
          (multiple-value-bind (restart timeline)
              (when immediately-reserve (physical-slot-primary-reserve-under-lock))
            (physical-slot-publish-create-under-lock name restart timeline temporary))))))

(defun physical-slot-recovery-write-lsn ()
  "Return the standby write endpoint, or the base end before a store exists."
  (if *physical-receive-store*
      (physical-store-written-lsn *physical-receive-store*)
      (getf *physical-recovery-state* :end)))

(defun physical-slot-recovery-durable-lsn ()
  "Return the standby flushed endpoint, or the base end before a store exists."
  (if *physical-receive-store*
      (physical-store-flushed-lsn *physical-receive-store*)
      (getf *physical-recovery-state* :end)))

(defun physical-slot-current-prefix-timeline (lsn)
  "Find the timeline containing the prefix ending at LSN for slot advancement."
  (if (recovery-in-progress-p)
      (if *physical-receive-store*
          (physical-store-prefix-timeline *physical-receive-store* lsn)
          (getf *physical-recovery-state* :timeline))
      (if (= *wal-insert-timeline* 1) 1
          (timeline-at-point
           (1- lsn) (timeline-check-lineage
                     (timeline-parse-history
                      *wal-insert-timeline* (bytes->string (timeline-history-bytes *wal-insert-timeline*))))))))

(defun physical-slot-retained-catalog-evidence (store replay target)
  "Recover a catalog horizon from the checked applied prefix through TARGET."
  (assert (not (sb-thread:holding-mutex-p *wal-lock*)))
  (sb-thread:with-mutex ((physical-store-mutex store))
    (physical-store-check-live store)
    (physical-store-read-retained-control store (physical-store-control-snapshot store))
    (physical-follow-call-with-receive-root
     store
     (lambda ()
       (let ((candidate (physical-follow-copy-replay-candidate store))
             (*wal-recovery-reservation-batch-clean-p* nil)
             (evidence nil))
         ;; The original mutex prevents spool mutation. The checked copy may
         ;; take its own mutex as the mapper reads the durable records.
         (setf (physical-store-mutex candidate) (sb-thread:make-mutex))
         (physical-slot-check-receive-chain
          candidate (physical-follow-controller-index candidate) replay
          :on-record
          (lambda (record)
            (let ((end (wal-record-end record)) (type (wal-record-type record)))
              (when (<= end target)
                (cond
                  ((= type +wal-record-batch-start+)
                   (wal-note-recovery-batch-record record))
                  ((= type +wal-record-running-xacts+)
                   (let ((xmin (running-xacts-catalog-xmin
                                (wal-validate-empty-metadata-terminal
                                 record *wal-recovery-reservation-batch-clean-p*))))
                     (setf *wal-recovery-reservation-batch-clean-p* nil)
                     (when xmin
                       (setf evidence (list end xmin (physical-store-prefix-timeline candidate end))))))
                  (t
                   (setf *wal-recovery-reservation-batch-clean-p* nil)
                   (when (or (= type +wal-record-end-of-recovery+) (= type +wal-record-clog-reset+))
                     (setf evidence nil))))))))
         evidence)))))

(defun physical-slot-standby-logical-advance-p (slot frontier)
  (and slot *physical-receive-store*
       (wal-logical-slot-p slot)
       (equal "pgoutput" (wal-replication-slot-plugin slot))
       (null (wal-replication-slot-child-owner slot))
       (wal-replication-slot-logical-provenance slot)
       (eq :reserved (wal-replication-slot-wal-status slot))
       (wal-replication-slot-confirmed-flush-lsn slot)
       (logical-slot-standby-policy-covers-p
        slot (getf *physical-recovery-state* :source-logical-fact) frontier)))

(defun physical-slot-prepare-retained-catalog-evidence (name target)
  "Capture a standby slot and replay position before reading retained WAL."
  (multiple-value-bind (slot store replay)
      (sb-thread:with-mutex (*wal-lock*)
        (let* ((slot (wal-find-usable-replication-slot-under-lock name))
               (store *physical-receive-store*)
               (replay *last-replay-lsn*)
               (confirmed (and slot (wal-replication-slot-confirmed-flush-lsn slot))))
          (when (and (recovery-in-progress-p)
                     (physical-slot-standby-logical-advance-p slot replay)
                     (null (wal-replication-slot-active-owner slot))
                     (<= confirmed (min target replay))
                     (null (physical-replay-catalog-evidence-at (min target replay))))
            (values slot store replay))))
    (when slot
      (let ((evidence (physical-slot-retained-catalog-evidence store replay (min target replay))))
        (when evidence
          (list slot store evidence))))))

(defun wal-advance-standby-logical-slot-under-lock (slot target frontier &optional retained)
  "Save a pgoutput filter position without releasing its proven restart anchor."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (let ((confirmed (wal-replication-slot-confirmed-flush-lsn slot))
        (name (wal-replication-slot-name slot)))
    (unless (physical-slot-standby-logical-advance-p slot frontier)
      (ereport "55000" "logical slot ~s cannot advance in standby recovery" name))
    (when (wal-replication-slot-active-owner slot)
      (ereport "55006" "replication slot ~s is active" name))
    (when (< target confirmed)
      (ereport "55000" "cannot advance replication slot ~s backwards" name))
    (destructuring-bind (&optional end xmin timeline)
        (or (physical-replay-catalog-evidence-at target)
            (and (eq slot (first retained)) (eq *physical-receive-store* (second retained))
                 (third retained)))
      (let ((candidate (wal-copy-replication-slot-with-profile slot)))
        (when (and end (eql timeline (physical-slot-current-prefix-timeline end)))
          (logical-slot-apply-catalog-evidence candidate target (cons end xmin)))
        (when (> target confirmed)
          (setf (wal-replication-slot-confirmed-flush-lsn candidate) target
                (wal-replication-slot-confirmed-timeline candidate)
                (physical-slot-current-prefix-timeline target)))
        (when (or (> target confirmed)
                  (not (eql (wal-replication-slot-catalog-xmin slot)
                            (wal-replication-slot-catalog-xmin candidate))))
          (logical-slot-save-update-under-lock slot candidate))))
    target))

(defun wal-advance-physical-replication-slot (name target &key allow-standby-logical)
  "Advance a reserved slot up to durable primary WAL or standby replay.
Save the candidate before changing the stable slot object; TARGET may be an
interior position on a standby."
  (unless (typep target '(integer 1 18446744073709551615))
    (ereport "22023" "invalid target WAL LSN"))
  (when (recovery-in-progress-p)
    (physical-slot-check-live-admission)
    (check-physical-recovery-work))
  (let ((retained (when allow-standby-logical
                    (physical-slot-prepare-retained-catalog-evidence name target))))
    (sb-sys:without-interrupts
      (sb-thread:with-mutex (*wal-lock*)
        (wal-check-healthy)
        (let* ((frontier (if (recovery-in-progress-p) *last-replay-lsn* *wal-durable-lsn*))
               (target (min target frontier))
               (slot (wal-find-usable-replication-slot-under-lock name)))
          (unless slot (ereport "42704" "replication slot ~s does not exist" name))

          (unless (wal-physical-slot-p slot)
            (progn
              (when (and allow-standby-logical (recovery-in-progress-p))
                (return-from wal-advance-physical-replication-slot
                  (wal-advance-standby-logical-slot-under-lock slot target frontier retained)))
              (ereport "0A000" "logical slot SQL advancement is not supported")))
          (when (and (wal-replication-slot-active-owner slot)
                     (not (physical-slot-owned-by-backend-p slot *backend*)))
            (ereport "55006" "replication slot ~s is active" name))
          (unless (and (eq :reserved (wal-replication-slot-wal-status slot))
                       (wal-replication-slot-restart-lsn slot))
            (ereport "55000" "replication slot ~s has never reserved WAL or is invalidated" name))
          (when (< target (wal-replication-slot-restart-lsn slot))
            (ereport "55000" "cannot advance replication slot ~s backwards" name))
          (when (> target (wal-replication-slot-restart-lsn slot))
            (let ((candidate (wal-copy-replication-slot-with-profile slot))
                  (timeline (physical-slot-current-prefix-timeline target)))
              (setf (wal-replication-slot-restart-lsn candidate) target
                    (wal-replication-slot-restart-timeline candidate) timeline)
              (wal-save-replication-slot candidate)
              (setf (wal-replication-slot-restart-lsn slot) target
                    (wal-replication-slot-restart-timeline slot) timeline)))
          (setf (wal-replication-slot-inactive-since slot) (postgres-current-timestamp))
          target)))))

(defun physical-slot-retained-for-cold-cleanup-p (slot)
  (let ((capability (wal-replication-slot-temporary-lifetime slot)))
    (and capability
         (physical-slot-lifetime-call-under-lock capability :cold-cleanup-retained-p slot))))

(defun wal-cleanup-backend-physical-slots (backend)
  "Drop temporary slots owned by BACKEND, checking each captured generation."
  (when backend
    (let ((slots
            (sb-thread:with-mutex (*wal-lock*)
              (physical-slot-check-names-under-lock)
              (loop for slot being the hash-values of *wal-replication-slots*
                    when (and (not (wal-replication-slot-creation-failed-p slot))
                              (not (physical-slot-retained-for-cold-cleanup-p slot))
                              (physical-slot-owned-by-backend-p slot backend))
                      collect slot)))
          (*backend* backend))
      (dolist (slot slots)
        (handler-case
            (wal-drop-replication-slot (wal-replication-slot-name slot) slot)
          (physical-slot-cold-cleanup-refusal (condition)
            (sb-thread:with-mutex (*wal-lock*)
              (physical-slot-lifetime-call-under-lock
               (wal-replication-slot-temporary-lifetime slot)
               :adopt-cold-cleanup slot condition))
            ;; Release WAL before taking the admission mutex to wake waiters.
            (call-with-live-operation-lock-if-needed
             (lambda () (sb-thread:condition-broadcast *live-operation-cv*))))))))
  (values))
