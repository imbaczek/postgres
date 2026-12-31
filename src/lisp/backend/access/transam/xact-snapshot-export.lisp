;;;; Capture WAL boundaries, export snapshot tokens and expire them at transaction end.

(in-package #:pg)

(defvar *wal-test-after-snapshot-boundary-registration-hook* nil)

(declaim (ftype function logical-slot-primary-history-under-lock logical-slot-make-snapshot-boundary logical-slot-creation-evidence-under-lock))

(defun wal-capture-snapshot-boundary-under-writer-lock
    (curcid register &key after-capture)
  "Capture a registered MVCC snapshot and its matching WAL position.

The caller holds *WRITE-LOCK*. This establishes the same brief writer barrier
used by logical slot startpoint selection in PostgreSQL; holding WAL before XID
publication makes the snapshot and durable WAL end one boundary. Pending page
publications are settled before selecting the durable LSN. The returned
restart LSN reaches back to the earliest pending first-batch start for an XID
in the snapshot, or remains at the durable prefix end if there is none.
History and logical policy evidence are copied under WAL before the snapshot's
XID critical section. The registration publishes the pin and its
immutable boundary together under the snapshot-count lock. It retains them
until release or pin transfer.
AFTER-CAPTURE runs under *WAL-LOCK* but after *XID-LOCK* is released."
  (unless (snapshot-registration-p register)
    (error "WAL snapshot boundaries require a snapshot-registration token"))
  (unless *wal-ready*
    (ereport "55000" "cannot capture a replication snapshot before WAL startup"))
  (call-with-settled-primary-snapshot
   (lambda ()
     (let ((history (logical-slot-primary-history-under-lock))
           (logical-fields (wal-current-logical-decoding-fields)))
       (multiple-value-bind (snapshot boundary-lsn restart-lsn)
           (sb-thread:with-mutex (*xid-lock*)
             (let* ((snapshot (make-snapshot-under-xid-lock curcid :register register))
                    (boundary-lsn *wal-durable-lsn*))
               (when *wal-test-after-snapshot-boundary-registration-hook*
                 (funcall *wal-test-after-snapshot-boundary-registration-hook* register))
               (let* ((pending (loop for xid in (snapshot-xip snapshot)
                                     for first-lsn = (gethash xid *wal-xid-first-lsn*)
                                     when first-lsn collect first-lsn))
                      (boundary (logical-slot-make-snapshot-boundary
                                 boundary-lsn pending history logical-fields))
                      (restart-lsn (snapshot-wal-boundary-restart-lsn boundary)))
                 ;; WAL remains locked until both the pin and its owners are frozen.
                 (sb-thread:with-mutex (*snapshot-count-lock*)
                   (unless (and (snapshot-registration-active-p register)
                                (eq snapshot (snapshot-registration-snapshot register)))
                     (error "snapshot registration was released during WAL boundary capture"))
                   (sb-sys:without-interrupts
                     (setf (gethash register *wal-snapshot-retention-pins*) restart-lsn
                           (snapshot-registration-wal-retention-lsn register) restart-lsn
                           (snapshot-registration-wal-boundary register) boundary)))
                 (values snapshot boundary-lsn restart-lsn))))
         (when after-capture
           (funcall after-capture snapshot boundary-lsn restart-lsn))
         (values snapshot boundary-lsn restart-lsn))))))

(declaim (ftype function catalog-sequence-bootstrap-snapshot))

(defun wal-capture-logical-snapshot-boundary-under-writer-lock
    (backend registration database-oid)
  "Capture sequence state under the same writer barrier as the slot boundary.

Sequence state is not MVCC. Copying it beside the boundary prevents a value
advanced during table copy from being installed before the older WAL events
that describe that advance, matching pg_dump's separate sequence-state phase.
Register the logical event interest before returning, while writers are still
excluded, so a sequence advance before slot publication remains streamable."
  (multiple-value-bind (snapshot boundary-lsn restart-lsn)
      (wal-capture-snapshot-boundary-under-writer-lock
       (backend-command-id backend) registration)
    (setf (snapshot-sequence-database-oid snapshot)
          (database-oid (get-database (backend-database backend)))
          (snapshot-sequence-states snapshot)
          (catalog-sequence-bootstrap-snapshot
           (get-database (backend-database backend)))
          (snapshot-sequence-state-captured-p snapshot) t)
    (wal-register-logical-catalog-event-interest-under-writer-lock
     registration database-oid)
    (values snapshot boundary-lsn restart-lsn)))

(defun wal-publish-replication-slot-under-wal-lock
    (name boundary-lsn restart-lsn register active-owner
     &optional active-xids database-oid (plugin "pg_lisp"))
  "Persist and publish a slot while *WAL-LOCK* protects its retention point.
The capture arm must remain held, older uncaptured XIDs must have drained, and
ON status must be durable before the slot is published. Validate the frozen
snapshot boundary and pin, then mint provenance before publishing the slot.
WAL exclusion keeps the snapshot pin until the durable slot takes its horizon;
validation under the snapshot-count lock linearizes creation against release."
  (sb-thread:with-mutex (*xid-lock*)
    (unless (plusp (hash-table-count *logical-capture-arming*))
      (error "logical slot publication requires an armed capture gate"))
    (when (loop for xid in *active-xids*
                  thereis (member (gethash xid *logical-capture-xid-modes* :capture)
                                  '(:skip :skip-written)))
      (error "logical slot publication requires uncaptured XIDs to drain")))
  (unless (getf (wal-current-logical-decoding-fields) :logical-decoding-enabled)
    (wal-invalid-input "logical slot publication requires durable enabled status"))
  (unless (wal-valid-replication-slot-name-p name)
    (ereport "42602" "invalid replication slot name \"~a\"" name))
  (unless (and (snapshot-registration-p register)
               (snapshot-registration-active-p register)
               (nth-value 1 (gethash register *wal-snapshot-retention-pins*)))
    (error "a replication slot must inherit an active snapshot WAL pin"))
  (when (gethash name *wal-replication-slots*)
    (ereport "42710" "replication slot \"~a\" already exists" name))
  (wal-check-replication-slot-capacity)
  (multiple-value-bind (provenance restart-timeline birth-timeline catalog-xmin)
      (logical-slot-creation-evidence-under-lock boundary-lsn restart-lsn register)
    (unless catalog-xmin
      (error "logical slot publication requires its registered catalog horizon"))
    (let ((publication-receipt (list :unpublished))
          (completed nil)
          (slot (make-wal-replication-slot
                 :name name :restart-lsn restart-lsn
                 :consistent-lsn boundary-lsn :plugin plugin
                 :logical-provenance provenance :restart-timeline restart-timeline
                 :catalog-xmin catalog-xmin
                 :invalidation-cause :none
                 :confirmed-flush-lsn (when (string= plugin "pgoutput") boundary-lsn)
                 :confirmed-timeline (when (string= plugin "pgoutput")
                                       birth-timeline)
                 :database-oid database-oid
                 :active-owner active-owner
                 :active-owner-backend (and active-owner *backend*))))
      (wal-slot-set-initial-profile slot *wal-new-slot-profile*)
      ;; Reserve the in-memory pin before slot-file I/O. The receipt distinguishes
      ;; an unpublished candidate from a possibly visible one; COMPLETED also
      ;; covers the remaining work after the directory is published.
      (unwind-protect
           (progn
             (setf (gethash name *wal-replication-slots*) slot)
             (wal-slot-seed-active-xids-under-wal-lock slot active-xids)
             (wal-create-replication-slot-file slot publication-receipt)
             ;; The durable slot now owns the same restart horizon; dropping
             ;; this temporary snapshot pin keeps one retention owner and lets
             ;; the configured slot cap invalidate it atomically at checkpoint.
             (release-snapshot-registration-wal-pin-under-wal-lock register)
             (setf completed t))
        (sb-sys:without-interrupts
          (wal-finish-replication-slot-creation-under-lock slot publication-receipt completed)
          (wal-refresh-logical-capture-slot-mirror-under-wal-lock)))
      slot)))

(defun wal-create-replication-slot-under-writer-lock
    (name curcid register &optional active-owner database-oid)
  "Persist a named restart point before exposing its captured snapshot."
  (unless (wal-valid-replication-slot-name-p name)
    (ereport "42602" "invalid replication slot name \"~a\"" name))
  (sb-thread:with-mutex (*xid-lock*)
    (unless (plusp (hash-table-count *logical-capture-arming*))
      (wal-invalid-input "logical slot creation requires an armed capture gate")))
  (wal-report-logical-decoding-status t)
  (let ((slot nil))
    (multiple-value-bind (snapshot boundary-lsn restart-lsn)
        (wal-capture-snapshot-boundary-under-writer-lock
         curcid register
         :after-capture
         (lambda (captured boundary restart)
           ;; AFTER-CAPTURE runs under *WAL-LOCK*: persist first, then publish
           ;; the in-memory retention entry seen by future checkpoints.
           (setf slot
                 (wal-publish-replication-slot-under-wal-lock
                  name boundary restart register active-owner
                  (snapshot-xip captured) database-oid))))
      (values snapshot boundary-lsn restart-lsn slot))))

(defun wal-publish-captured-replication-slot
    (name boundary-lsn restart-lsn register
     &optional active-owner active-xids database-oid (plugin "pg_lisp"))
  "Publish a captured slot after the wraparound gate has been released.

The active snapshot registration keeps RESTART-LSN pinned if a checkpoint runs
between snapshot capture and this durable publication."
  (sb-thread:with-mutex (*wal-lock*)
    (wal-check-healthy)
    (let ((slot
            (wal-publish-replication-slot-under-wal-lock
             name boundary-lsn restart-lsn register active-owner active-xids
             database-oid plugin)))
      ;; Switch atomically from the provisional snapshot interest to the durable
      ;; slot visible to catalog-event writers under this same WAL lock.
      (remhash register *wal-logical-catalog-event-interests*)
      slot)))

(declaim
 (ftype function
        register-exported-logical-snapshot
        remove-exported-logical-snapshot-token
        release-exported-logical-snapshot-for-slot))

(defun new-exported-logical-snapshot-token ()
  (let ((bytes (make-array 16 :element-type '(unsigned-byte 8))))
    (with-open-file (input #p"/dev/urandom" :element-type '(unsigned-byte 8))
      (unless (= (length bytes) (read-sequence bytes input))
        (error "could not read snapshot token entropy")))
    (format nil "pg_lisp_~{~2,'0X~}" (coerce bytes 'list))))

(defun export-transaction-snapshot ()
  "Export the current read-only RR snapshot until this transaction ends."
  (let* ((backend *backend*)
         (source (and backend (backend-transaction-snapshot backend)))
         (source-registration (and backend (backend-transaction-snapshot-registration backend)))
         (registration (make-snapshot-registration))
         (lease nil) (published nil) (state nil)
         (token (new-exported-logical-snapshot-token)))
    (unless (and backend (eq (backend-state backend) :in-progress)
                 (backend-explicit backend)
                 (backend-read-only backend)
                 (eq (backend-isolation-level backend) :repeatable-read)
                 source source-registration
                 (snapshot-registration-active-p source-registration)
                 (backend-transaction-schema-read-lock-held-p backend))
      (ereport "25001" "snapshot export requires a read-only REPEATABLE READ transaction"))
    (unwind-protect
         (let ((snapshot (copy-snapshot source)))
           (setf (snapshot-xip snapshot) (copy-list (snapshot-xip source))
                 (snapshot-sequence-states snapshot) (copy-tree (snapshot-sequence-states source)))
           (sb-sys:without-interrupts
             ;; The exporter already owns the read side; clone its lease without
             ;; queuing behind a writer that is waiting for that very lease.
             (sb-thread:with-mutex (*schema-lock-mutex*)
               (unless (backend-transaction-schema-read-lock-held-p backend)
                 (error "exporter schema lease expired"))
               (incf *schema-read-lock-count*)
               (setf lease t))
             (sb-thread:with-mutex (*xid-lock*)
               (register-active-snapshot snapshot registration))
             (setf state (make-exported-logical-snapshot
                          :token token :database-oid (database-oid (current-database))
                          :snapshot snapshot :registration registration
                          :schema-read-lock-held-p t))
             (sb-thread:with-mutex (*exported-logical-snapshot-lock*)
               (when (or (gethash token *transaction-exported-snapshots*)
                         (gethash token *exported-logical-snapshots*)
                         (gethash token *expired-exported-logical-snapshots*))
                 (error "duplicate exported snapshot token"))
               (push state (backend-transaction-exports backend))
               (setf (gethash token *transaction-exported-snapshots*) state)
               (setf lease nil published t)))
           token)
      (unless published
        (sb-sys:without-interrupts
          (sb-thread:with-mutex (*exported-logical-snapshot-lock*)
            (when (eq state (gethash token *transaction-exported-snapshots*))
              (remhash token *transaction-exported-snapshots*))
            (when state
              (setf (backend-transaction-exports backend)
                    (delete state (backend-transaction-exports backend) :test #'eq))))
          (unwind-protect
               (when (snapshot-registration-active-p registration)
                 (release-snapshot-registration registration))
            (when lease (release-schema-read-lock))))))))

(defun expire-transaction-exported-snapshots (backend)
  "Expire BACKEND's tokens while retaining leases for already-imported snapshots."
  (unless (backend-transaction-exports backend)
    (return-from expire-transaction-exported-snapshots (values)))
  (let ((states nil))
    (sb-sys:without-interrupts
      (sb-thread:with-mutex (*exported-logical-snapshot-lock*)
        (setf states (shiftf (backend-transaction-exports backend) nil))
        (dolist (state states)
          (remhash (exported-logical-snapshot-token state) *transaction-exported-snapshots*)))
      (let ((failure nil) (pending nil))
        (dolist (state states)
          (handler-case (expire-exported-logical-snapshot-state state)
            (error (condition)
              (push state pending)
              (unless failure (setf failure condition)))))
        (when pending
          (setf (backend-transaction-exports backend) pending))
        (when failure (error failure)))))
  (values))

(defun ensure-exported-snapshot-scope-can-end (backend)
  (when (and (eq backend *exported-snapshot-backend*)
             (not *exported-snapshot-cleanup*))
    (ereport "25001"
             "cannot end the transaction inside an exported snapshot scope")))
