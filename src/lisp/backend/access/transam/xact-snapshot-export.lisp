;;;; xact-snapshot-export.lisp -- Transaction snapshots and exported snapshot lifetimes.

(in-package #:pg)

(defun make-snapshot-under-xid-lock (curcid &key register)
  "Build a snapshot while the caller holds *XID-LOCK*.

During recovery, copy complete applied source membership into XIP after
checking its next XID and replay position against the acquisition boundary.
Otherwise use local active XIDs and leave source coverage incomplete.  The
snapshot retains its coverage and XIP for its lifetime."
  (when (and register (not (snapshot-registration-p register)))
    (error "REGISTER must be a snapshot-registration token or NIL"))
  (let* ((source (and (recovery-in-progress-p) (getf *physical-recovery-state* :source-xids)))
         (covered (and source (getf source :complete)))
         (xmax *next-xid*))
    (when covered
      (running-xacts-check-state source)
      (unless (and (= xmax (getf source :next-xid))
                   (eql *last-replay-lsn* (getf source :through)))
        (error "standby snapshot source membership differs from its applied boundary")))
    (let* ((xip (copy-list (if covered (getf source :running) *active-xids*)))
           (xmin (if xip (reduce #'min xip) xmax))
           (snapshot (make-snapshot-struct :xmin xmin :xmax xmax :xip xip :curcid curcid
                                           :source-xids-complete-p (not (null covered))
                                           :origin (incf *concurrent-index-snapshot-origin*)
                                           :database (and *backend* (backend-database *backend*))
                                           :concurrent-index-safe-p *concurrent-index-snapshot-safe-p*)))
      (when register (register-active-snapshot snapshot register))
      snapshot)))

(defun call-with-settled-primary-snapshot (function)
  "Settle pending primary WAL publications before capturing a fresh snapshot.
Admission or startup quiescence keeps the primary role stable. Hold WAL through
FUNCTION so its XID lock follows WAL and another thread cannot publish between
settlement and capture. A poisoned settlement triggers fail-stop after releasing
WAL. Errors from FUNCTION do not themselves poison WAL.

C's GetSnapshotData reads the process array. Buffer and SLRU writes separately
check LSNs to flush WAL before data. This queue settlement is an additional step
in this server's snapshot capture."
  (let ((failure nil) (settling nil) (settled nil))
    (sb-sys:without-interrupts
      (unwind-protect
           (sb-sys:with-local-interrupts
             (sb-thread:with-mutex (*wal-lock*)
               (unless (and *wal-ready* (not (recovery-in-progress-p)))
                 (error "primary snapshot capture requires stable primary storage"))
               (handler-case
                   (progn
                     (wal-check-healthy)
                     (setf settling t)
                     (wal-settle-page-publications-under-lock)
                     (setf settled t))
                 (error (condition)
                   (if *wal-poisoned* (setf failure condition) (error condition))))
               (unless failure (funcall function))))
        (cond
          (failure (wal-fail-stop failure))
          ((and settling (not settled) *wal-poisoned*)
           (when (fboundp 'request-fast-shutdown)
             (ignore-errors (funcall (symbol-function 'request-fast-shutdown))))))))))

(defun make-snapshot (curcid &key register)
  "Capture a fresh snapshot after settling the pending primary WAL prefix.
In recovery or before WAL startup, take only the XID lock. Callers handle reuse
of transaction and portal snapshots."
  (flet ((capture ()
           (sb-thread:with-mutex (*xid-lock*)
             (make-snapshot-under-xid-lock curcid :register register))))
    (if (and *wal-ready* (not (recovery-in-progress-p)))
        (call-with-settled-primary-snapshot #'capture)
        (capture))))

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
               (push state (gethash backend *transaction-exported-snapshot-owners*))
               (setf (gethash token *transaction-exported-snapshots*) state)
               (setf lease nil published t)))
           token)
      (unless published
        (sb-sys:without-interrupts
          (sb-thread:with-mutex (*exported-logical-snapshot-lock*)
            (when (eq state (gethash token *transaction-exported-snapshots*))
              (remhash token *transaction-exported-snapshots*))
            (when state
              (let ((remaining (delete state (gethash backend *transaction-exported-snapshot-owners*) :test #'eq)))
                (if remaining
                    (setf (gethash backend *transaction-exported-snapshot-owners*) remaining)
                    (remhash backend *transaction-exported-snapshot-owners*)))))
          (unwind-protect
               (when (snapshot-registration-active-p registration)
                 (release-snapshot-registration registration))
            (when lease (release-schema-read-lock))))))))

(defun expire-transaction-exported-snapshots (backend)
  "Expire BACKEND's tokens while retaining leases for already-imported snapshots."
  (let ((states nil))
    (sb-sys:without-interrupts
      (sb-thread:with-mutex (*exported-logical-snapshot-lock*)
        (setf states (gethash backend *transaction-exported-snapshot-owners*))
        (remhash backend *transaction-exported-snapshot-owners*)
        (dolist (state states)
          (remhash (exported-logical-snapshot-token state) *transaction-exported-snapshots*)))
      (let ((failure nil) (pending nil))
        (dolist (state states)
          (handler-case (expire-exported-logical-snapshot-state state)
            (error (condition)
              (push state pending)
              (unless failure (setf failure condition)))))
        (when pending
          (sb-thread:with-mutex (*exported-logical-snapshot-lock*)
            (setf (gethash backend *transaction-exported-snapshot-owners*) pending)))
        (when failure (error failure)))))
  (values))

(defun validate-standard-snapshot-use (backend)
  "Match CreateReplicationSlot's checks before retaining a transaction snapshot."
  (unless (and (backend-explicit backend) (eq (backend-state backend) :in-progress))
    (ereport "XX000" "SNAPSHOT 'use' must be called inside a transaction"))
  (unless (eq (backend-isolation-level backend) :repeatable-read)
    (ereport "XX000" "SNAPSHOT 'use' requires REPEATABLE READ isolation"))
  (unless (backend-read-only backend)
    (ereport "XX000" "SNAPSHOT 'use' requires a read-only transaction"))
  (when (or (backend-first-snapshot-set backend)
            (backend-transaction-snapshot backend)
            (backend-holds-schema-read-lock-p backend))
    (ereport "XX000" "SNAPSHOT 'use' must be called before any query")))

(defun %create-standard-logical-slot (slot-name snapshot-action)
  "Publish a confirmed slot; only USE transfers MVCC and schema ownership to SQL."
  (unless *backend* (ereport "55000" "slot creation requires an active backend"))
  (unless (member snapshot-action '(:nothing :use))
    (ereport "0A000" "standard snapshot export is not implemented"))
  (when (eq snapshot-action :use) (validate-standard-snapshot-use *backend*))
  (prepare-xid-wraparound-for-statement *backend*)
  (let* ((backend *backend*)
         (registration (make-snapshot-registration))
         (owner (gensym "STANDARD-LOGICAL-SLOT-"))
         (database-id (database-oid (get-database (backend-database backend))))
         (schema-lease nil) (installed nil) (returned nil))
    (unwind-protect
         (progn
           (when (eq snapshot-action :use)
             (acquire-schema-read-lock (lambda () (setf schema-lease t))))
           (multiple-value-bind (snapshot boundary)
               (wait-for-xid-wraparound
                backend
                (lambda ()
                  (with-write-lock
                    (wal-report-logical-decoding-status t)
                    (multiple-value-bind (snapshot boundary restart)
                        (wal-capture-snapshot-boundary-under-writer-lock
                         (backend-command-id backend) registration)
                      ;; Writers must see the slot before they can produce WAL
                      ;; after this boundary, including XIDs absent from XIP.
                      (when *logical-test-after-snapshot-capture-hook*
                        (funcall *logical-test-after-snapshot-capture-hook*
                                 slot-name boundary))
                      (logical-test-failpoint
                       :after-snapshot-boundary-capture slot-name boundary)
                      (logical-test-failpoint
                       :before-initial-slot-publication slot-name boundary)
                      (wal-publish-captured-replication-slot
                       slot-name boundary restart registration owner
                       (snapshot-xip snapshot) database-id "pgoutput")
                      (values snapshot boundary)))))
             (logical-test-failpoint :after-initial-slot-file-publication slot-name boundary)
             (when (eq snapshot-action :use)
               (sb-sys:without-interrupts
                 (setf (backend-transaction-snapshot backend) snapshot
                       (backend-transaction-snapshot-registration backend) registration
                       (backend-transaction-schema-read-lock-held-p backend) schema-lease
                       (backend-first-snapshot-set backend) t
                       schema-lease nil installed t))
               (logical-test-failpoint :after-standard-snapshot-installation slot-name boundary))
             (wal-release-replication-slot-owner slot-name owner)
             (setf owner nil returned t)
             (values boundary nil)))
      ;; A permanent slot remains durable even when the command or its SQL
      ;; transaction fails. In particular, uncertain rename/fsync keeps its pin.
      (when owner (ignore-errors (wal-release-replication-slot-owner slot-name owner)))
      (cond
        ((and installed (not returned))
         (release-backend-transaction-snapshot backend))
        ((not installed)
         (when (snapshot-registration-active-p registration)
           (release-snapshot-registration registration))))
      (when schema-lease (release-schema-read-lock)))))

(defun create-standard-logical-slot (slot-name snapshot-action)
  (unless *backend* (ereport "55000" "slot creation requires an active backend"))
  (unless (member snapshot-action '(:nothing :use))
    (ereport "0A000" "standard snapshot export is not implemented"))
  (when (eq snapshot-action :use) (validate-standard-snapshot-use *backend*))
  (call-with-logical-capture-armed
   (lambda () (%create-standard-logical-slot slot-name snapshot-action))
   :activation (make-wal-logical-info-activation :slot-name slot-name)))

(defun create-sql-logical-replication-slot (name plugin temporary twophase failover)
  "Create a confirmed SQL logical slot at a real capture boundary on a primary.
Only pgoutput and false TEMPORARY, TWOPHASE, and FAILOVER are supported.
The SQL caller handles strict NULLs.  A real transaction XID is rejected with
25001; a read transaction without one may proceed.  Arm capture outside the
slot lifecycle mutex, then use the private confirmed-slot core under that mutex."
  (unless (and *backend* (not (eq (backend-replication-mode *backend*) :physical)))
    (ereport "55000" "logical decoding requires a database connection"))
  (prevent-recovery-primary-operation "SQL logical slot creation")
  (when (backend-xid *backend*)
    (ereport "25001" "cannot create logical replication slot in transaction that has performed writes"))
  (unless (string= plugin "pgoutput")
    (ereport "0A000" "unsupported logical output plugin ~s" plugin))
  (when temporary (ereport "0A000" "temporary logical replication slots are not supported"))
  (when twophase (ereport "0A000" "two-phase logical replication slots are not supported"))
  (when failover (ereport "0A000" "failover logical replication slots are not supported"))
  (let ((*wal-new-slot-profile* :text))
    (call-with-logical-capture-armed
     (lambda ()
       (sb-thread:with-mutex (*logical-slot-lifecycle-lock*)
         (%create-standard-logical-slot name :nothing)))
     :activation (make-wal-logical-info-activation :slot-name name))))

(defun %create-exported-logical-snapshot-slot (slot-name &optional (plugin "pg_lisp"))
  "Create an unconfirmed logical slot and return its copy boundary and token.

Unlike the in-process WITH-EXPORTED-SNAPSHOT helper, this keeps the snapshot
registration and schema read lease in a process registry until the wire
copy-complete handshake. This follows snapbuild.c's exported consistent
snapshot lifecycle."
  (unless *backend*
    (ereport "55000" "logical snapshot export requires an active backend"))
  (unless (eq (backend-state *backend*) :idle)
    (ereport "25001" "cannot export a replication snapshot inside a transaction"))
  (prepare-xid-wraparound-for-statement *backend*)
  (let* ((backend *backend*)
         (registration (make-snapshot-registration))
         (owner (gensym "LOGICAL-SNAPSHOT-SLOT-"))
         (database-id
           (database-oid (get-database (backend-database backend))))
         (schema-lock-held nil)
         (published nil)
         (registered nil)
         (token-published nil)
         (returned nil)
         (snapshot nil)
         (boundary-lsn nil)
         (slot-object nil)
         (token (new-exported-logical-snapshot-token)))
    (unwind-protect
         (progn
           (acquire-schema-read-lock
            (lambda () (setf schema-lock-held t)))
           (multiple-value-bind (captured captured-boundary restart-lsn)
               (wait-for-xid-wraparound
                backend
                (lambda ()
                  (with-write-lock
                    (wal-report-logical-decoding-status t)
                    (wal-capture-logical-snapshot-boundary-under-writer-lock
                     backend registration database-id))))
             (setf snapshot captured
                   boundary-lsn captured-boundary)
             ;; Run the transition race after capture releases *WRITE-LOCK* but
             ;; before slot publication, as the in-process copy helper does.
             (when *logical-test-after-snapshot-capture-hook*
               (funcall *logical-test-after-snapshot-capture-hook*
                        slot-name boundary-lsn))
             ;; snapbuild.c pins the consistent point before exposing its slot.
             (logical-test-failpoint
              :after-snapshot-boundary-capture slot-name boundary-lsn)
             (logical-test-failpoint
              :before-initial-slot-publication slot-name boundary-lsn)
             (setf slot-object
                   (wal-publish-captured-replication-slot
                    slot-name captured-boundary restart-lsn registration owner
                    (snapshot-xip captured) database-id plugin)
                   published t)
             (logical-test-failpoint
              :after-initial-slot-file-publication slot-name boundary-lsn)
             (logical-test-failpoint
              :before-snapshot-token-publication slot-name boundary-lsn)
             ;; The registry owns the schema lease as soon as the token becomes
             ;; visible. Keep that ownership transfer atomic with its local flags.
             (sb-sys:without-interrupts
               (register-exported-logical-snapshot
                (make-exported-logical-snapshot
                 :slot-name slot-name :slot-object slot-object
                 :token token :database-oid database-id
                 :snapshot snapshot :registration registration
                 :schema-read-lock-held-p schema-lock-held))
               (setf token-published t
                     registered t
                     schema-lock-held nil))
             ;; As with ExportSnapshot, release slot runtime ownership before
             ;; the token is returned so the importer can connect independently.
             (wal-release-replication-slot-owner slot-name owner)
             (setf owner nil)
             (logical-test-failpoint
              :after-snapshot-token-publication slot-name boundary-lsn)
             (setf returned t)
             (values boundary-lsn token)))
      (when (and token-published (not returned))
        (ignore-errors (remove-exported-logical-snapshot-token token))
        (setf token-published nil registered nil))
      (when owner
        (ignore-errors (wal-release-replication-slot-owner slot-name owner)))
      (when (and published (not registered))
        (ignore-errors (wal-drop-replication-slot slot-name)))
      (unless registered
        (when (snapshot-registration-active-p registration)
          (ignore-errors (release-snapshot-registration registration)))
        (when schema-lock-held
          (ignore-errors (release-schema-read-lock))))
      (ignore-errors
       (wal-release-logical-catalog-event-interest registration)))))

(defun create-exported-logical-snapshot-slot (slot-name &optional (plugin "pg_lisp"))
  (unless *backend* (ereport "55000" "logical snapshot export requires an active backend"))
  (unless (eq (backend-state *backend*) :idle)
    (ereport "25001" "cannot export a replication snapshot inside a transaction"))
  (call-with-logical-capture-armed
   (lambda () (%create-exported-logical-snapshot-slot slot-name plugin))
   :activation (make-wal-logical-info-activation :slot-name slot-name)))

(defun import-exported-logical-snapshot (token)
  "Import TOKEN into the current read-only RR transaction as an independent pin.

The generated copier carries coverage and other value slots.  The imported
snapshot owns copies of XIP and sequence states."
  (unless (and *backend*
               (eq (backend-state *backend*) :in-progress)
               (backend-explicit *backend*)
               (eq (backend-isolation-level *backend*) :repeatable-read)
               (backend-read-only *backend*)
               (null (backend-xid *backend*))
               (null (backend-transaction-snapshot *backend*))
               (not (backend-first-snapshot-set *backend*)))
    (ereport "25001"
             "SET TRANSACTION SNAPSHOT requires an unused read-only REPEATABLE READ transaction"))
  (let ((registration nil)
        (installed nil)
        (schema-lease nil)
        (database-id (database-oid (current-database))))
    (unwind-protect
         ;; Keep token validation and publication of the independent MVCC pin
         ;; serialized with invalidation. Importers take registry -> XID ->
         ;; snapshot locks, matching PostgreSQL's exported snapshot handoff.
         (sb-thread:with-mutex (*exported-logical-snapshot-lock*)
           (let* ((generic-state (gethash token *transaction-exported-snapshots*))
                  (state (or (gethash token *exported-logical-snapshots*) generic-state)))
             (unless (and state
                          (snapshot-registration-active-p
                           (exported-logical-snapshot-registration state)))
               (ereport "22023" "exported logical snapshot token is invalid or expired"))
             (unless (= database-id
                        (exported-logical-snapshot-database-oid state))
               (ereport "22023" "exported logical snapshot belongs to another database"))
             (when *logical-test-after-snapshot-token-lookup-hook*
               (funcall *logical-test-after-snapshot-token-lookup-hook* state))
             (let* ((source-snapshot (exported-logical-snapshot-snapshot state))
                    (snapshot (copy-snapshot source-snapshot)))
               (setf (snapshot-xip snapshot) (copy-list (snapshot-xip source-snapshot))
                     (snapshot-sequence-states snapshot)
                     (copy-tree (snapshot-sequence-states source-snapshot))
                     registration (make-snapshot-registration))
               (when generic-state
                 (setf (snapshot-curcid snapshot) (backend-command-id *backend*)))
               (sb-sys:without-interrupts
                 (when generic-state
                   (sb-thread:with-mutex (*schema-lock-mutex*)
                     (unless (exported-logical-snapshot-schema-read-lock-held-p state)
                       (error "exported snapshot schema lease expired"))
                     (incf *schema-read-lock-count*)
                     (setf schema-lease t)))
                 (sb-thread:with-mutex (*xid-lock*)
                   (register-active-snapshot snapshot registration))
                 (setf (backend-transaction-snapshot *backend*) snapshot
                       (backend-transaction-snapshot-registration *backend*)
                       registration
                       (backend-first-snapshot-set *backend*) t
                       (backend-snapshot *backend*) snapshot
                       (backend-transaction-schema-read-lock-held-p *backend*) schema-lease
                       schema-lease nil
                       installed t)
                 (unless generic-state
                   (register-exported-logical-snapshot-importer
                    state registration *backend*)))
               (logical-test-failpoint :after-snapshot-import token))))
      (unless installed
        (unwind-protect
             (when registration (release-snapshot-registration registration))
          (when schema-lease (release-schema-read-lock)))))))

(defun ensure-exported-snapshot-scope-can-end (backend)
  (when (and (eq backend *exported-snapshot-backend*)
             (not *exported-snapshot-cleanup*))
    (ereport "25001"
             "cannot end the transaction inside an exported snapshot scope")))

(defun %call-with-exported-snapshot (slot-name function)
  "Run FUNCTION against a read-only RR snapshot and retain SLOT-NAME's WAL.

Like PostgreSQL's logical snapbuild path, this owns a read-only REPEATABLE READ
snapshot for the initial copy. The named slot survives the dynamic scope and
must be dropped after logical consumption. Schema-changing commands and
VACUUM FULL wait for this scope. The caller keeps logical capture armed. This
function rechecks wraparound admission after arming and flushes the logical
decoding ON record before acquiring the schema read lock or capturing the
snapshot and slot.
A failed copy can leave the named slot for the caller to remove."
  (unless *backend*
    (ereport "55000" "exported snapshots require an active backend"))
  (unless (eq (backend-state *backend*) :idle)
    (ereport "25001"
             "cannot export a snapshot from inside a transaction"))
  ;; Match statement-start admission before this transaction can publish the
  ;; long-lived snapshot that wraparound coordination must drain.
  (prepare-xid-wraparound-for-statement *backend*)
  (wal-report-logical-decoding-status t)
  (let ((backend *backend*))
    (with-schema-read-lock
      (let ((registration (make-snapshot-registration))
            (slot-owner (gensym "EXPORTED-SNAPSHOT-SLOT-"))
            (database-id
              (database-oid (get-database (backend-database backend))))
            (started nil)
            (body-completed nil)
            (initial-copy-committed-p nil)
            (snapshot nil)
            (boundary-lsn nil))
        (let ((*exported-snapshot-backend* backend))
          (multiple-value-prog1
              (unwind-protect
                   (progn
                     (sb-sys:without-interrupts
                       ;; Mark cleanup ownership before touching backend state. A
                       ;; cancel can then never strand a partially initialized
                       ;; transaction in a reusable backend.
                       (clear-backend-command-id-used backend)
                       (setf started t
                             (backend-explicit backend) t
                             (backend-isolation-level backend) :repeatable-read
                             (backend-read-only backend) t
                             (backend-command-id backend) 0
                             (backend-xid backend) nil
                             (backend-snapshot backend) nil
                             (backend-transaction-snapshot backend) nil
                             (backend-transaction-snapshot-registration backend) nil
                             (backend-first-snapshot-set backend) nil
                             (backend-dirty-relations backend) '()
                             (backend-logical-change-bytes backend) 0))
                     (set-backend-state backend :in-progress)
                     (multiple-value-bind (captured-snapshot captured-boundary
                                           restart-lsn)
                         ;; Ordinary statement startup holds *XID-WRAP-LOCK* while
                         ;; registering its snapshot. Keep the same admission
                         ;; handshake here; the registration's temporary WAL pin
                         ;; protects the captured boundary after the gate opens.
                         (wait-for-xid-wraparound
                          backend
                          (lambda ()
                            (with-write-lock
                              (wal-capture-logical-snapshot-boundary-under-writer-lock
                               backend registration database-id))))
                       (setf snapshot captured-snapshot
                             boundary-lsn captured-boundary)
                       (when *logical-test-after-snapshot-capture-hook*
                         (funcall *logical-test-after-snapshot-capture-hook*
                                  slot-name boundary-lsn))
                       ;; Slot fsync can take longer than snapshot capture. Publish
                       ;; after releasing *XID-WRAP-LOCK* while the registered
                       ;; snapshot continues to pin the required WAL.
                       (wal-publish-captured-replication-slot
                        slot-name captured-boundary restart-lsn registration
                        slot-owner (snapshot-xip captured-snapshot)
                        database-id)
                       ;; Publish the retained RR snapshot before user code can run.
                       (sb-sys:without-interrupts
                         (setf (backend-transaction-snapshot backend) snapshot
                               (backend-transaction-snapshot-registration backend)
                               registration
                               (backend-first-snapshot-set backend) t
                               (backend-snapshot backend) snapshot))
                       (let ((*current-snapshot* snapshot))
                         (multiple-value-prog1
                             (funcall function snapshot boundary-lsn)
                           (setf body-completed t)))))
                (unwind-protect
                     (unwind-protect
                          (when started
                            (let ((*exported-snapshot-cleanup* t))
                              (if (and body-completed
                                       (not (eq (backend-state backend) :aborted)))
                                  (handler-case
                                      (progn
                                        (commit-transaction)
                                        (setf initial-copy-committed-p t))
                                    (error (condition)
                                      (ignore-errors (abort-transaction))
                                      (error condition)))
                                  (abort-transaction))))
                       (when initial-copy-committed-p
                         ;; SnapBuild confirms its consistent point after the
                         ;; copy consumer ends, while its exact slot owner is held.
                         (wal-finalize-replication-slot-copy
                          slot-name boundary-lsn slot-owner)))
                  ;; Capture can fail after registering but before ownership moves
                  ;; into BACKEND. Release that token here; release is idempotent if
                  ;; commit or abort already retired it.
                  (unwind-protect
                       (when (snapshot-registration-active-p registration)
                         (release-snapshot-registration registration))
                    (unwind-protect
                         (wal-release-logical-catalog-event-interest registration)
                      (sb-sys:without-interrupts
                        (wal-release-replication-slot-owner
                         slot-name slot-owner))))))))))))

(defun call-with-exported-snapshot (slot-name function)
  "Admit wraparound before activation and keep capture armed through publication.
The arm prevents logical decoding from being disabled while the snapshot and
its slot are created."
  (unless *backend* (ereport "55000" "exported snapshots require an active backend"))
  (unless (eq (backend-state *backend*) :idle)
    (ereport "25001" "cannot export a snapshot from inside a transaction"))
  (prepare-xid-wraparound-for-statement *backend*)
  (call-with-logical-capture-armed
   (lambda () (%call-with-exported-snapshot slot-name function))
   :activation (make-wal-logical-info-activation :slot-name slot-name)))

(defmacro with-exported-snapshot
    ((snapshot-var start-lsn-var &key slot-name) &body body)
  "Bind SNAPSHOT-VAR and START-LSN-VAR during a pinned initial-copy scope.

SLOT-NAME is a required lowercase replication-slot name. The durable slot
remains after BODY and should be dropped when its WAL is no longer needed."
  (unless slot-name
    (error "WITH-EXPORTED-SNAPSHOT requires :SLOT-NAME"))
  `(call-with-exported-snapshot
    ,slot-name
    (lambda (,snapshot-var ,start-lsn-var)
      ,@body)))
