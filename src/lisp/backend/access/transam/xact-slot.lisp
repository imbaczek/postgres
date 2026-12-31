;;;; Tie logical slot creation and imported snapshots to transaction lifetime.

(in-package #:pg)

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
        (when slot-object (ignore-errors (wal-drop-replication-slot slot-name slot-object))))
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
