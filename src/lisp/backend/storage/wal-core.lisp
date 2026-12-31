;;;; wal.lisp -- small physical WAL with full-page after-images.

(in-package #:pg)

(defconstant +wal-control-maximum-bytes+ 1024
  "Maximum control line characters, excluding its terminating newline.")

(declaim (ftype function logical-slot-continuation-gc-fenced-p))

(declaim (ftype function wal-fpw-rebind-incarnation))

(declaim (ftype function wal-logical-decoding-status-record-info
                wal-logical-status-from-checkpoint wal-logical-status-next))

(declaim (ftype function wal-current-full-page-writes-fields
                wal-fpw-note-published-checkpoint wal-fpw-state-from-checkpoint
                wal-fpw-state-next wal-fpw-install-recovered-state wal-fpw-prepare-recovery))

(declaim (ftype function wal-full-page-writes-change-record-info))

(declaim (ftype function wal-parameter-change-record-info wal-recover-resource-parameters))

(declaim (ftype function wal-running-xacts-record-info
                wal-append-running-xacts-under-lock))

(declaim (ftype function wal-end-of-recovery-record-info))

(defvar *wal-keep-size-mb* 0
  "Published wal_keep_size mirror in MB; retention uses a captured configuration.")

(defparameter *max-slot-wal-keep-bytes* (* 1024 1024 1024)
  "Published slot limit mirror in bytes; NIL means unlimited.
Retention uses the policy captured from an installed configuration.")

(defstruct wal-slot-retention-policy
  "MODE is :bytes or :segments; LIMIT is the selected byte cap, or NIL for
unlimited. Segment mode rounds the cap down to whole segments for recycling.
MAX-WAL-BYTES sets the normal WAL window used by catalog status."
  mode limit (max-wal-bytes 1073741824))

(defvar *wal-slot-retention-policy* nil
  "Published slot policy mirror; NIL before configuration is installed.
Runtime retention requires a captured installed policy.")

(defvar *wal-replication-slot-loss-collector* nil
  "Dynamically bound list receiving durably invalidated slots during WAL maintenance.")

(defvar *wal-slot-recycling-pending* nil
  "One process-local pending recycling ticket, retained across cancellation.")

(defvar *wal-shutdown-defer-recycling* nil)

(declaim (ftype function wal-capture-slot-recycling-work))

(declaim (ftype function cleanup-invalidated-logical-replication-state))

(defstruct (commit-policy
            (:constructor %make-commit-policy (local-durability remote-wait)))
  "Requested local durability and remote wait, captured before publication.
This policy is a choice, distinct from a WAL receipt's historical facts."
  (local-durability :flush :read-only t)
  (remote-wait nil :read-only t))

(defun wal-require-local-commit-durability (mode)
  "Validate the local durability policy before publication."
  (unless (member mode '(:flush :async))
    (ereport "XX000" "invalid local commit durability policy"))
  mode)

;; Historical facts for one accepted commit: XID, immutable source identity,
;; that transaction's terminal end, and whether WAL durability was observed.
;; NIL is a valid explicit source.  Without WAL the end and proof are NIL;
;; the direct CLOG commit can nevertheless be durable.

(defstruct (wal-commit-receipt
            (:constructor %make-wal-commit-receipt (xid source-id terminal-end wal-durable-p)))
  ;; This data-only snapshot owns no backend, spool or callback and is never
  ;; upgraded later.
  (xid nil :read-only t)
  (source-id nil :read-only t)
  (terminal-end nil :read-only t)
  (wal-durable-p nil :read-only t))

(defstruct wal-replication-slot
  "KIND distinguishes logical and physical slots, including unbound logical slots.
Active owners are process-local. The child-owner import token is durable and
read-only; the appropriate codec stores durable slot fields.
Startup checks known logical provenance system IDs against the local cluster.
Logical updates guard identity, progress and the first terminal cause."
  name database-oid restart-lsn consistent-lsn confirmed-flush-lsn active-owner
  active-owner-backend
  ;; Process-local publication and retirement state. An uncertain logical slot
  ;; keeps its old pin and requires a cold load before further use.
  (drop-claim nil) (creation-failed-p nil) (state-uncertain-p nil)
  (catalog-xmin nil)
  (logical-provenance nil :read-only t)
  (child-owner nil :read-only t)
  confirmed-timeline invalidation-cause
  (plugin "pg_lisp")
  (kind :logical) system-id restart-timeline (temporary-p nil) temporary-owner
  (temporary-lifetime nil :read-only t)
  (inactive-since 0)
  (pending-xids (make-hash-table :test #'eql))
  (wal-status :reserved))

(declaim (special *wal-replication-slots*))

(defvar *wal-slot-profiles* (make-hash-table :test #'eq :weakness :key :synchronized t)
  "Immutable transport profiles; synchronized for readers outside *WAL-LOCK*.")

(defvar *wal-new-slot-profile* :text
  "Transport profile selected for the current slot-creation operation.")

(defun wal-slot-profile (slot)
  (gethash slot *wal-slot-profiles* :text))

(defun wal-slot-set-initial-profile (slot profile)
  "Set a profile before SLOT is published; never mutate an existing profile."
  (unless (member profile '(:text :binary-bytea))
    (error "invalid replication slot transport profile ~s" profile))
  (when (or (nth-value 1 (gethash slot *wal-slot-profiles*))
            (and (boundp '*wal-replication-slots*)
                 (eq slot (gethash (wal-replication-slot-name slot) *wal-replication-slots*))))
    (error "replication slot transport profile is already initialized or published"))
  (setf (gethash slot *wal-slot-profiles*) profile)
  slot)

(defvar *physical-slot-horizons*
  (make-hash-table :test #'eq :weakness :key :synchronized t)
  "Optional durable data and catalog horizons, keyed by physical slot generation.")

(defun physical-slot-horizons (slot)
  "Return the stored (data catalog) FullTransactionIds, or NIL when both are absent."
  (gethash slot *physical-slot-horizons*))

(defun (setf physical-slot-horizons) (horizons slot)
  "Store HORIZONS as supplied, or clear the stored pair when HORIZONS is NIL."
  (if horizons
      (setf (gethash slot *physical-slot-horizons*) horizons)
      (remhash slot *physical-slot-horizons*))
  horizons)

(defun wal-copy-replication-slot-with-profile (slot)
  "Copy a slot while preserving its durable side metadata."
  (let ((copy (copy-wal-replication-slot slot)))
    (unless (eq (wal-slot-profile slot) :text)
      (wal-slot-set-initial-profile copy (wal-slot-profile slot)))
    (let ((horizons (physical-slot-horizons slot)))
      (when horizons (setf (physical-slot-horizons copy) (copy-list horizons))))
    copy))

(defun wal-logical-slot-p (slot)
  "Test the explicit slot kind; a nullable database alone does not identify it."
  (eq :logical (wal-replication-slot-kind slot)))

(declaim (ftype function logical-slot-continuation-check-slot))

(declaim (ftype function physical-slot-check-temporary-live-under-lock
                physical-slot-check-temporary-candidate-under-lock
                physical-slot-temporary-drop-under-lock
                physical-slot-lifetime-call-under-lock))

(defun wal-require-known-replication-slot (slot)
  "Reject failed creation or uncertain state until a cold load."
  ;; A failed publication may still be visible on disk and must retain its pin.
  (when (wal-replication-slot-creation-failed-p slot)
    (ereport "55000" "replication slot ~s creation failed; restart required"
             (wal-replication-slot-name slot)))
  (when (wal-replication-slot-state-uncertain-p slot)
    (ereport "55000" "replication slot ~s state is uncertain; restart required"
             (wal-replication-slot-name slot)))
  slot)

(defun wal-require-usable-replication-slot (slot)
  ;; Pending retirement permits only a retry with the stored claim.
  (wal-require-known-replication-slot slot)
  (when (wal-replication-slot-drop-claim slot)
    (ereport "55000" "replication slot ~s has a pending drop"
             (wal-replication-slot-name slot)))
  slot)

(declaim (special *wal-lock*))

(declaim (ftype function physical-slot-check-name-under-lock physical-slot-finish-name-removal-under-lock))

(declaim (ftype function physical-slot-check-file-operation-name))

(defun wal-find-usable-replication-slot-under-lock (name)
  ;; Look up and check the generation while the registry is locked.
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  ;; Group admission follows the actual registry lookup, before callers use it.
  (physical-slot-check-name-under-lock name)
  (let ((slot (gethash name *wal-replication-slots*)))
    (when slot
      (wal-require-usable-replication-slot slot)
      (when (wal-physical-slot-p slot)
        (physical-slot-check-temporary-live-under-lock slot))
      (logical-slot-continuation-check-slot slot))))

(defun wal-require-logical-slot (slot)
  "Reject physical slots before logical decoding or acknowledgment."
  (wal-require-usable-replication-slot slot)
  (unless (wal-logical-slot-p slot)
    (ereport "55000" "physical replication slot cannot use logical acknowledgment or decoding"))
  slot)

(defun wal-physical-slot-p (slot)
  "Test the explicit physical kind, not the database field."
  (eq :physical (wal-replication-slot-kind slot)))

(defvar *wal-physical-sender-xmins* (make-hash-table :test #'eq)
  "Transient data horizons of slotless senders, guarded by *WAL-LOCK*.")

(defun wal-logical-slot-covered-p (slot end-lsn)
  "Check that all positions in SLOT are covered by a WAL prefix ending at END-LSN."
  (let ((confirmed (wal-replication-slot-confirmed-flush-lsn slot)))
    (and (typep end-lsn '(unsigned-byte 64))
         (<= (wal-replication-slot-restart-lsn slot) end-lsn)
         (<= (wal-replication-slot-consistent-lsn slot) end-lsn)
         (or (null confirmed) (<= confirmed end-lsn)))))

(defun wal-standby-logical-catalog-xmin (slot system-id replay-lsn next-xid history policy)
  "Return the catalog pin of a usable logical slot covered by this replay boundary."
  (declare (notinline logical-slot-provenance-system-id))
  (let ((provenance (wal-replication-slot-logical-provenance slot))
        (horizon (wal-replication-slot-catalog-xmin slot)))
    (when (and system-id provenance (running-xacts-normal-xid-p horizon)
               (eql system-id (logical-slot-provenance-system-id provenance))
               (eq :reserved (wal-replication-slot-wal-status slot))
               (not (or (wal-replication-slot-drop-claim slot)
                        (wal-replication-slot-creation-failed-p slot)
                        (wal-replication-slot-state-uncertain-p slot)))
               (wal-logical-slot-covered-p slot replay-lsn)
               (<= (xid-epoch-start (min next-xid +max-xid+)) horizon next-xid)
               (<= (- next-xid horizon) #x80000000)
               (logical-slot-history-positions-p slot history)
               (logical-slot-standby-policy-covers-p slot policy replay-lsn))
      horizon)))

(defun wal-physical-feedback-horizons (xmin &key include-senders logical-system-id replay-lsn next-xid
                                              logical-history logical-policy)
  "Return separate data and catalog minima under the slot registry lock.
Registered physical slots contribute their durable data and catalog horizons
unless their WAL status is lost. INCLUDE-SENDERS adds transient data horizons
from slotless senders. With LOGICAL-SYSTEM-ID and LOGICAL-HISTORY, also consider
logical catalog horizons covered by replay."
  (let ((catalog-xmin nil))
    (flet ((note-catalog (catalog)
             (when catalog
               (setf catalog-xmin (if catalog-xmin (min catalog-xmin catalog) catalog)))))
      (sb-thread:with-mutex (*wal-lock*)
        (loop for slot being the hash-values of *wal-replication-slots*
              do (cond ((and (wal-physical-slot-p slot)
                             (not (eq :lost (wal-replication-slot-wal-status slot))))
                        (destructuring-bind (&optional data catalog) (physical-slot-horizons slot)
                          (when data (setf xmin (min xmin data)))
                          (note-catalog catalog)))
                       ((and logical-system-id logical-history (wal-logical-slot-p slot))
                        (note-catalog (wal-standby-logical-catalog-xmin
                                       slot logical-system-id replay-lsn next-xid logical-history logical-policy)))))
        (when include-senders
          (loop for sender-xmin being the hash-values of *wal-physical-sender-xmins*
                do (setf xmin (min xmin sender-xmin))))))
    (values xmin catalog-xmin)))

(defun wal-limit-xmin-by-physical-feedback (xmin &key include-senders include-catalog)
  "Lower XMIN to retained physical feedback. Include catalog pins only on request."
  (multiple-value-bind (data catalog) (wal-physical-feedback-horizons xmin :include-senders include-senders)
    (if (and include-catalog catalog) (min data catalog) data)))

(defun wal-transactional-ddl-slot-plugin-p (plugin)
  (equal plugin "pg_lisp_transactional"))

(defun wal-native-slot-plugin-p (plugin)
  "Whether PLUGIN uses the private native logical protocol."
  (or (equal plugin "pg_lisp") (wal-transactional-ddl-slot-plugin-p plugin)))

(defun wal-valid-slot-plugin-state-p (plugin database-oid confirmed-flush-lsn)
  "A standard slot must be database-bound and confirmed in its first durable image."
  (or (equal plugin "pg_lisp")
      (and (wal-transactional-ddl-slot-plugin-p plugin) database-oid)
      (and (equal plugin "pgoutput") database-oid confirmed-flush-lsn)))

(defvar *wal-lock* (sb-thread:make-mutex :name "pg wal and page cache lock"))
(defvar *wal-page-cache* (make-hash-table :test #'equal))
(defvar *wal-clean-read-token* nil
  "Issued under WAL exclusion when neither dirty nor pending pages exist.
Revoke before staging the first new page, even in a private batch.")
(defvar *wal-page-cache-xids* (make-hash-table :test #'equal))

(defconstant +wal-transaction-buffer-pages+ 1024
  "Bound reusable transaction pages and the corresponding record storage.")

(defparameter *wal-dirty-resident-limit-pages* +wal-transaction-buffer-pages+
  "Maximum dirty page vectors across the shared cache, private batch and pending owner.")

(defparameter *wal-transaction-spool-memory-bytes* (* +wal-transaction-buffer-pages+ +blcksz+)
  "Resident transaction records per owner. Logical capture and maintenance have separate budgets.")

(defstruct wal-dirty-store spool (next-slot 0) (free-slots nil) (resident 0) (disk-refs 0))

(defstruct wal-dirty-reference store key
           ;; A version owns either a page or a spill slot, never both.
           (backing (error "missing dirty page storage") :type (or vector (integer 0 *)) :read-only t)
           checksum recyclable-p
           (certified-zero-gap 0 :type fixnum :read-only t)
           ;; An insert records its stamped predecessor (zero for a new
           ;; page). Other writes replace the hint with a claim or NIL.
           (redo-source nil :type (or null (unsigned-byte 64) wal-heap-claim) :read-only t))

(declaim (inline wal-dirty-reference-page wal-dirty-reference-slot))

(defun wal-dirty-reference-page (reference)
  "Return the resident vector, or NIL for a spill slot including slot zero."
  (let ((backing (wal-dirty-reference-backing reference)))
    (when (vectorp backing) backing)))

(defun wal-dirty-reference-slot (reference)
  "Require a spill slot before seeking or returning it to the free list."
  (the (integer 0 *) (wal-dirty-reference-backing reference)))

(defvar *wal-dirty-store* nil)

(declaim (notinline logical-spool-path logical-spool-stream))

(defvar *wal-page-batch* nil)
(defvar *wal-page-batch-xids* nil)
(defvar *wal-page-batch-scratch* nil
  "Optional (pages . contributors) cons bound for a statement to reuse empty batch maps.")
(defvar *wal-row-page-write-p* nil
  "True only while executing certified SQL row writes.")

(defvar *wal-page-batch-split* nil)
(defvar *wal-xid-first-lsn* (make-hash-table :test #'eql))
(defvar *wal-snapshot-retention-pins* (make-hash-table :test #'eq))
(defvar *wal-replication-slots* (make-hash-table :test #'equal))

(defvar *standby-logical-slots-awaiting-replay* nil
  "Copied slot entries held out of the public registry until receive WAL proves them.")

(defvar *standby-logical-slots-rejected* nil
  "Copied slots whose proof failed; their durable files still fence promotion.")

(defvar *max-replication-slots* 10
  "Shared capacity for all public slot names, including temporary and lost slots.")

(declaim (ftype function logical-slot-continuation-cold-check-admission))

;; Check a supplied count and maximum, including the zero-capacity case.

(defun wal-check-replication-slot-capacity-for-count (count maximum)
  (unless (and (typep count '(integer 0 *)) (typep maximum '(integer 0 *)))
    (error "replication slot capacity requires nonnegative counts"))
  (when (zerop maximum)
    (ereport "55000" "replication slots require max_replication_slots greater than zero"))
  (when (>= count maximum)
    (ereport "53400" "all replication slots are in use"))
  (values))

;; Public slot creation checks cold admission before shared capacity.

(defun wal-check-replication-slot-capacity ()
  "Check shared capacity under WAL, counting temporary and lost slots too."
  (logical-slot-continuation-cold-check-admission)
  (wal-check-replication-slot-capacity-for-count
   (hash-table-count *wal-replication-slots*) *max-replication-slots*))

(defvar *wal-logical-catalog-event-interests* (make-hash-table :test #'eq))
(defvar *wal-logical-slot-owner* nil)
(defvar *wal-pending-btree-split* nil)
(defvar *wal-pending-deletes* '())
(defvar *wal-catalog-flush-generation* 0)
(defvar *wal-poisoned* nil)
(defvar *wal-end-lsn* 0)
(defvar *wal-checkpoint-lsn* 0)

(defvar *wal-insert-timeline* 1
  "Committed insertion identity; a pending recovery child must not overwrite it.")

(defvar *wal-checkpoint-timeline* 1
  "Timeline of the checkpoint record, independently of current insertion.")

(defvar *wal-prev-timeline* 1
  "Previous recovery timeline, as C XLogCtl PrevTimeLineID; persists across checkpoints.")

(defvar *wal-segment-namespace* :timeline
  "Explicit filename grammar; changing insertion TLI never reinterprets old names.")

(defvar *wal-checkpoint-snapshot* nil
  "Facts belonging to the published checkpoint, never a merely flushed candidate.")

(defconstant +wal-empty-outcome-time+ -9223372036854775808
  "Initial maximum for an empty, fully observed WAL9 history.")

(defvar *wal-outcome-max-time* nil
  "Latest wall clock value among ordered commit and abort records.
The WAL lock protects the primary value. NIL means coverage is unknown.")

(defun wal-outcome-time-fields (maximum)
  "Encode a known maximum even when no outcomes have occurred yet."
  (when maximum (list :outcome-max-time maximum)))

(defun wal-note-outcome-under-lock (timestamp)
  "Advance coverage with the signed timestamp of an appended terminal."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (when *wal-outcome-max-time*
    (setf *wal-outcome-max-time* (max *wal-outcome-max-time* timestamp))))

(defvar *wal-control-metadata* nil)

(defvar *wal-xid-reserved-through* nil)

(defvar *wal-durable-lsn* 0)

(defvar *wal-storage-incarnation* (gensym "WAL-STORE-")
  "WAL-owned token for the local insertion domain, retained across reload.
It is separate from the source identity used for remote acknowledgments.")

(defvar *wal-fpw-state* nil
  "Primary policy evidence under WAL lock: NIL is unknown, :UNRECOVERED awaits redo.
A state with ENABLED NIL is known OFF. It belongs to the current storage
incarnation and is reconstructed from checkpoint and WAL, not a control extension.")

(defvar *wal-logical-policy* nil
  "WAL-owned logical status evidence; NIL is unknown, :UNRECOVERED awaits redo.")

(defvar *wal-logical-info* nil
  "Immutable logical info for the current storage incarnation.
Writers hold the XID lock. Owner cleanup may sample the published
object to recognize a transaction end that needs no cache update.")

(defvar *wal-logical-info-generation* 0
  "Monotone generation under XID lock; CLOG rebind retains the same generation.")

(defvar *wal-logical-info-activations* (make-hash-table :test #'eq)
  "Activation interest tokens, protected by the XID lock.")

(defvar *wal-logical-info-disable-pending* nil
  "Deferred logical info disable request, protected by the WAL lock.")

(defvar *logical-capture-force* nil
  "Capture mode for new XIDs, protected by the XID lock and changed under WAL.")

(declaim (ftype function wal-reset-logical-policy-under-lock
                wal-current-logical-decoding-fields wal-prepare-logical-policy-recovery
                wal-install-recovered-logical-policy wal-logical-note-published-checkpoint
                wal-logical-capture-required-under-lock-p
                wal-process-pending-logical-disable-under-lock))

(defstruct (wal-writer-position
            (:constructor make-wal-writer-position (incarnation timeline end)))
  "An LSN bound to the storage incarnation and insertion timeline that own it."
  (incarnation nil :read-only t) (timeline nil :read-only t) (end 0 :read-only t))

(defvar *wal-explicit-write-frontier* nil)

(defvar *wal-async-flush-frontier* nil)

(defun wal-require-no-pending-storage ()
  "Require both page and CLOG debt to be absent before changing storage."
  (wal-require-no-pending-page-publication)
  (clog-require-no-pending-commits))

(declaim (ftype function clog-require-no-pending-commits))

(declaim (special *query-temp-file-limit-bytes*)
         (notinline query-temp-cleanup-domain-identity query-temp-cleanup-domain-lock
                    query-temp-cleanup-owner-domain query-temp-cleanup-owner-state
                    logical-spool-owner logical-spool-closed-p logical-spool-failed-p))

(defvar *wal-temp-cleanup-domain* nil
  "Cleanup authority for primary WAL spools, tied to the WAL lock and store identity.
Publication and shared scratch references still determine each spool's lifetime.")

(defun wal-temp-cleanup-domain-under-lock ()
  "Return this store's domain under the WAL lock; reject stale authority.
An empty previous domain can be replaced after the store incarnation changes."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (let ((domain *wal-temp-cleanup-domain*))
    (when (and domain (not (eq *wal-lock* (query-temp-cleanup-domain-lock domain))))
      (wal-invalid-input "temporary cleanup belongs to another WAL lock"))
    (when (and domain
               (not (eq *wal-storage-incarnation* (query-temp-cleanup-domain-identity domain))))
      (unless (query-temp-cleanup-domain-empty-p domain)
        (wal-invalid-input "temporary cleanup belongs to the previous WAL store"))
      (setf domain nil))
    (or domain
        (setf *wal-temp-cleanup-domain*
              (make-query-temp-cleanup-domain *wal-lock* *wal-storage-incarnation*)))))

(defun call-with-wal-temp-cleanup-domain (function)
  (let ((domain (wal-temp-cleanup-domain-under-lock)))
    (call-with-query-temp-cleanup-domain domain *wal-storage-incarnation* function)))

(defun make-wal-owned-spool ()
  "Create and adopt a private spool before it can be used or published.
The caller must keep allocation, adoption and publication uninterruptible."
  (call-with-wal-temp-cleanup-domain
   (lambda ()
     (let* ((*query-temp-file-limit-bytes* nil)
            (spool (make-logical-spool)))
       (adopt-query-temp-owner-by-domain (logical-spool-owner spool) *wal-temp-cleanup-domain*)
       spool))))

(defun call-with-wal-spool-owner (spool function)
  "Rebind SPOOL's owner under the current WAL domain for later use."
  (call-with-wal-temp-cleanup-domain
   (lambda ()
     (unless (eq *wal-temp-cleanup-domain*
                 (query-temp-cleanup-owner-domain (logical-spool-owner spool)))
       (wal-invalid-input "temporary spool does not belong to this WAL store"))
     (call-with-logical-spool-owner spool function))))

(defun wal-close-owned-spool (spool)
  "Close SPOOL or retry its closed owner's cleanup, requiring resolution."
  (call-with-wal-spool-owner
   spool
   (lambda ()
     (if (logical-spool-closed-p spool)
         (retry-query-temp-owner-cleanup (logical-spool-owner spool))
         (close-logical-spool spool))
     (unless (eq :resolved (query-temp-cleanup-owner-state (logical-spool-owner spool)))
       (error "WAL temporary spool cleanup failed"))))
  (values))

(defun wal-retry-pending-temp-cleanup-under-lock ()
  "Retry WAL temporary cleanup even when WAL is poisoned.
Shutdown calls this before health-checked finalization. It does not settle
pending page publications or CLOG debt."
  (call-with-wal-temp-cleanup-domain
   (lambda () (retry-pending-query-temp-cleanup *wal-temp-cleanup-domain*)))
  (values))

(defun wal-require-no-temp-cleanup-under-lock ()
  "Require the domain to be empty at a storage identity or shutdown boundary.
This is separate from the checks for pending page and CLOG debt."
  (let ((domain (wal-temp-cleanup-domain-under-lock)))
    (unless (query-temp-cleanup-domain-empty-p domain)
      (wal-invalid-input "temporary cleanup prevents WAL storage replacement")))
  (values))

(declaim (ftype function wal-logical-info-publish-under-lock))

(defun wal-revoke-clean-token-under-lock ()
  "Exclude optimistic readers before a new authority becomes visible.
Even an empty handoff can recycle a map without a dirty install."
  (when *wal-clean-read-token*
    (sb-thread:barrier (:write) (setf *wal-clean-read-token* nil))))

(defun wal-replace-storage-incarnation-under-lock (&optional begin-publication)
  "Rotate local WAL store identity only after pending page and CLOG debt is gone.
This identity is separate from the source used for remote acknowledgments."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (require-primary-wal-writer-retired-under-lock)
  (wal-require-no-pending-storage)
  (wal-require-no-temp-cleanup-under-lock)
  (wal-revoke-clean-token-under-lock)
  (when begin-publication (funcall begin-publication))
  (smgr-settle-deferred-pages)
  (let ((incarnation (gensym "WAL-STORE-")))
    (wal-logical-info-publish-under-lock nil :rebase t :incarnation incarnation)
    (setf *wal-fpw-state* nil)
    (wal-reset-logical-policy-under-lock)
    incarnation))

(defvar *wal-ready* nil)
(defvar *wal-output-stream* nil)
(defvar *wal-output-segment* nil)
(defvar *wal-new-segments* '())
(defvar *wal-test-pause-at* nil)
(defvar *wal-test-pause-relfilenode* nil)
(defvar *wal-test-pause-fired* nil)
(defvar *wal-vacuum-full-publication* nil)
(defvar *wal-test-before-vacuum-full-catalog-record-appended-hook* nil)
(defvar *wal-test-before-vacuum-full-catalog-flush-hook* nil)
(defvar *wal-test-after-vacuum-full-catalog-flush-hook* nil)
(defvar *wal-test-pause-lock*
  (sb-thread:make-mutex :name "pg WAL test pause"))

;; BACKEND is defined later in the ASDF component order; its accessor cannot be
;; inlined safely into this earlier storage component.
(declaim (special *backend* *xid-lock* *active-xids*)
         (notinline backend-xid))
(declaim (ftype function wal-test-pause wal-test-pause-once
                wal-checkpoint
                wal-drop-replication-slot
                wal-release-replication-slot-owner
                wal-invalidate-lagging-replication-slots-under-wal-lock
                wal-remove-checkpointed-segments
                wal-remove-checkpointed-segments-under-wal-lock
                wal-atomic-write-bytes
                wal-append-logical-changes
                wal-recovery-accept-logical-change-chunk
                wal-recovery-finish-logical-change-batch
                wal-recovery-reset-logical-change-batch
                clog-get clog-set clog-reset clog-fsync clog-file-extent))
(declaim (notinline pg-class-relfilenode pg-index-relfilenode
                    database-tables database-indexes catalog-databases))

(defun wal-directory ()
  (pgdata-resolve-path "pg_wal/" *pgdata*))

;; Private staging observation hook; OBSERVER may be NIL.  Otherwise it receives
;; (event operation name fd &optional destination).  Events are :created,
;; :opened-existing, :written, :before-unlink, :unlinked, :before-install and
;; :installed.  NAME identifies the path involved in the event; DESTINATION names
;; the installed path for install events.  :written reports synced bytes, which
;; may already have matched without a write.
;;
;; FD is borrowed and valid only during the callback.  It may be NIL after a
;; prefix stream closes; an observer needing the inode later must dup it at
;; :created.  File creation, file sync plus :written, and namespace changes are
;; paired with their events while interrupts are masked.
;; A callback may exit nonlocally; the caller's cleanup still owns its resources.
;; An event does not itself certify directory durability or grant source-file authority.
(defun wal-staging-observe (observer event operation name fd &optional destination)
  (when observer (funcall observer event operation name fd destination)))

(defun wal-parent-directory (directory)
  (let* ((path (pathname directory))
         (parts (pathname-directory path))
         (parent-parts (if (and parts
                                (not (eq (car (last parts)) :absolute)))
                           (butlast parts)
                           parts)))
    (if (equal parts parent-parts)
        path
        (make-pathname :directory parent-parts
                       :name nil :type nil :version nil
                       :defaults path))))

(defun wal-ensure-directory-durable (directory &optional borrowed-fd mode)
  "Create DIRECTORY's path and sync each parent entry.
MODE applies only to a newly created leaf. A borrowed FD instead names an
existing context directory whose binding is checked before syncing it."
  (when borrowed-fd
    (unless (and (typep borrowed-fd '(integer 0 2147483647))
                 (physical-image-context-p *physical-image-context*)
                 (member borrowed-fd
                         (cons (physical-image-context-root-fd *physical-image-context*)
                               (mapcar #'cdr (physical-image-context-children *physical-image-context*))))
                 (equal (pathname directory) (physical-image-fd-path borrowed-fd)))
      (error "existing WAL directory differs from its borrowed descriptor"))
    (physical-image-check-context *physical-image-context*)
    (physical-image-check-children *physical-image-context*)
    (physical-image-check-directory borrowed-fd)
    (sb-posix:fsync borrowed-fd)
    (return-from wal-ensure-directory-durable (pathname directory)))
  (let* ((path (pathname directory))
         (parent (wal-parent-directory path)))
    (unless (equal path parent)
      (wal-ensure-directory-durable parent)
      (if mode
          (handler-case
              (sb-posix:mkdir (namestring path) mode)
            (sb-posix:syscall-error (condition)
              (unless (= (sb-posix:syscall-errno condition) sb-posix:eexist)
                (error condition))))
          (ensure-directories-exist (merge-pathnames "wal-directory-dummy" path)))
      (fsync-directory parent))
    path))

(defun wal-segment-filename (segment timeline namespace)
  "Encode the C timeline/log/segment identity with the native .wal suffix."
  (unless (and (typep segment '(integer 0 1099511627775))
               (typep timeline '(integer 1 4294967295))
               (eq namespace :timeline))
    (error "invalid native WAL segment identity"))
  (let ((per-id (floor (ash 1 32) +wal-segment-size+)))
    (format nil "~8,'0X~8,'0X~8,'0X.wal"
            timeline (floor segment per-id) (mod segment per-id))))

(defun wal-parse-segment-name (name namespace)
  "Decode a canonical timeline-qualified WAL filename stem."
  (when (and (eq namespace :timeline) (stringp name) (= (length name) 24)
             (every (lambda (char) (find char "0123456789ABCDEF")) name))
    (let* ((timeline (parse-integer name :start 0 :end 8 :radix 16))
           (log (parse-integer name :start 8 :end 16 :radix 16))
           (low (parse-integer name :start 16 :end 24 :radix 16))
           (per-id (floor (ash 1 32) +wal-segment-size+)))
      (when (and (plusp timeline) (< low per-id))
        (values timeline (+ (* log per-id) low))))))

(defun wal-segment-path (segment &optional (timeline *wal-insert-timeline*)
                                   (namespace *wal-segment-namespace*))
  (merge-pathnames (wal-segment-filename segment timeline namespace) (wal-directory)))

(defun wal-shell-file-command (template filename path setting &key restart-file)
  "Expand the file, path, and literal-percent escapes in a WAL shell command.
The setting supplies shell quoting. Expand each replacement exactly once."
  (with-output-to-string (command)
    (loop for offset below (length template)
          for character = (char template offset)
          do (cond
               ((char/= character #\%) (write-char character command))
               ((= (incf offset) (length template))
                (error "incomplete ~a placeholder" setting))
               (t
                (case (char template offset)
                  (#\% (write-char #\% command))
                  (#\f (write-string filename command))
                  (#\p (write-string path command))
                  (#\r
                   (unless restart-file (error "unsupported ~a placeholder" setting))
                   (write-string restart-file command))
                  (otherwise (error "unsupported ~a placeholder" setting))))))))

(defun wal-run-cancellable-restore-shell (command directory check)
  (let ((process nil) (finished nil))
    (unwind-protect
         (progn
           (funcall check)
           (sb-sys:without-interrupts
             ;; With no inherited stdin, SBCL gives the shell its own process group.
             (setf process (sb-ext:run-program "/bin/sh" (list "-c" command)
                                               :directory directory :input nil :output nil
                                               :error nil :wait nil)))
           (loop while (sb-ext:process-alive-p process)
                 do (funcall check) (sleep 0.05))
           (sb-ext:process-wait process)
           (setf finished t)
           (+ (if (eq (sb-ext:process-status process) :signaled) 128 0)
              (sb-ext:process-exit-code process)))
      (when process
        (unless finished
          (sb-ext:process-kill process sb-posix:sigkill :process-group)
          (sb-ext:process-wait process))
        (sb-ext:process-close process)))))

(defun wal-run-restore-command (template name directory-fd &key directory check restart-file
                                                             (setting "restore_command"))
  "Run a restore command with an absolute output path through the held descriptor.
When CHECK signals cancellation, terminate and reap the owned shell."
  (let* ((output (format nil "/proc/~d/fd/~d/~a" (sb-posix:getpid) directory-fd name))
         (command (wal-shell-file-command template name output setting :restart-file restart-file)))
    (if check
        (wal-run-cancellable-restore-shell command directory check)
        (nth-value 2
                   (uiop:run-program (list "/bin/sh" "-c" command) :directory directory
                                                                   :output nil :error-output nil :ignore-error-status t)))))

(defvar *wal-offline-segment-fallback* nil)

(defun wal-read-segment-path (segment &optional (timeline *wal-insert-timeline*)
                                        (namespace *wal-segment-namespace*))
  ;; The offline fallback applies only when the local segment is absent.
  (let ((path (wal-segment-path segment timeline namespace)))
    (if (and *wal-offline-segment-fallback* (not *physical-image-context*)
             (handler-case (progn (sb-posix:lstat (namestring path)) nil)
               (sb-posix:syscall-error (condition)
                 (if (= (sb-posix:syscall-errno condition) sb-posix:enoent)
                     t
                     (error condition)))))
        (or (funcall *wal-offline-segment-fallback* path) path)
        path)))

(defun wal-control-path ()
  (pgdata-resolve-path "global/pg_wal_control" *pgdata*))

(defun wal-replication-slot-directory ()
  (merge-pathnames "pg_replslot/" *pgdata*))

(defun wal-replication-slot-path (name)
  (slot-state-path (wal-replication-slot-directory) name))

(defun wal-check-read-page (page relfilenode block)
  "Reject an unstamped page read from disk when durable checksum mode is enabled.
Return PAGE for the remaining read checks."
  (when (and page (getf *wal-control-metadata* :page-checksum-version)
             (zerop (page-u64 page +pd-lsn-off+)))
    (ereport "XX001" "unstamped page in qualified relation ~a block ~a"
             relfilenode block))
  page)

(defun wal-check-persisted-page
    (stream relfilenode block page fork &optional (start 0) (end (length page)) nblocks)
  "In checksum mode, require a complete stamped page with a valid location checksum.
Permit overwrite or append without leaving a storage gap."
  (when (getf *wal-control-metadata* :page-checksum-version)
    (unless (and (typep block '(unsigned-byte 32))
                 (<= block (or nblocks (relation-nblocks stream)))
                 (= (- end start) +blcksz+)
                 (plusp (page-u64 page (+ start +pd-lsn-off+)))
                 (wal-verify-page page relfilenode block fork start end))
      (error "qualified relation write requires a complete, stamped page without a storage gap"))))

(declaim (inline wal-page-key))

(defun wal-page-key (relfilenode block &optional (fork :main))
  (list relfilenode fork block))

(defun wal-page-key-hash (key)
  "Mix the relation into the low bits SBCL uses for the bucket index.
The low 29 bits of the golden ratio multiplier keep the product of a
32-bit node and the multiplier in a positive 64-bit SBCL fixnum."
  (declare (optimize (speed 3)))
  (let ((node (first key)) (block (third key)))
    (if (and (typep node '(unsigned-byte 32)) (typep block '(unsigned-byte 32)))
        (logand most-positive-fixnum
                (logxor (* node #x1e3779b9) block (if (eq (second key) :main) 0 #x1000193)))
        (sxhash key))))

(defun make-wal-page-map (size)
  "Use the page fields directly to avoid recursive EQUAL hashing on each probe.
EQUAL still distinguishes colliding keys."
  (make-hash-table :test #'equal :size size :hash-function #'wal-page-key-hash))

(declaim (inline copy-private-page))

(defun copy-private-page (page &optional scratch)
  "Copy a whole page at the buffer or WAL ownership boundary. Count new
vectors separately from copies into caller-owned storage."
  (if scratch
      (progn (note-storage-event :page-reuse) (replace scratch page))
      (progn (note-storage-event :page-copies) (copy-seq page))))

(defun wal-prepare-dirty-page (page owned-p)
  "Clear persisted metadata on the vector WAL will own.
OWNED-P transfers the caller's private PAGE. Otherwise copy PAGE first."
  (wal-clear-page-stamp (if owned-p page (copy-private-page page))))

(defun wal-copy-dirty-page (page)
  (wal-prepare-dirty-page page nil))

(define-condition wal-dirty-store-error (error)
  ((cause :initarg :cause :reader wal-dirty-store-error-cause))
  (:report (lambda (condition stream)
             (format stream "dirty page scratch failure: ~a"
                     (wal-dirty-store-error-cause condition)))))

(defun wal-dirty-ensure-spool (store)
  "Adopt scratch before publishing it in STORE or opening its file."
  (unless (wal-dirty-store-spool store)
    (sb-sys:without-interrupts
      (setf (wal-dirty-store-spool store) (make-wal-owned-spool))))
  (let ((spool (wal-dirty-store-spool store)))
    (when (or (logical-spool-closed-p spool) (logical-spool-failed-p spool))
      (error "dirty page scratch is not writable"))
    (call-with-wal-spool-owner spool (lambda () (logical-spool-ensure-file spool)))
    spool))

(defconstant +wal-dirty-visibility-reserve-pages+ 4
  "Maximum resident slots reserved for visibility pages within the dirty page limit.")

(defvar *wal-dirty-page-recycle-pool* nil
  "Bounded vector of retired page copies reusable by the current maintenance scan.")

(declaim (ftype function buf-page-borrowed-p))

(defstruct wal-transaction-buffers
  "Scratch for the primary WAL lock. Retain at most 8 MiB each of retired
page vectors and record payloads. A page must be retired and unborrowed.
Taking it transfers exclusive ownership. A record is eligible only after
its transaction spool closes. MAPS holds one pair of small empty page and
contributor tables after the corresponding transaction has retired."
  (lock *wal-lock*)
  (pages (make-array +wal-transaction-buffer-pages+ :fill-pointer 0 :initial-element nil))
  (events (cons 0 nil))
  (maps (cons nil nil))
  control-template
  anchor-directory)

(defvar *wal-transaction-buffers* (make-wal-transaction-buffers))

(defun wal-transaction-buffers-under-lock ()
  "An isolated reader with a private WAL lock cannot access the primary pools."
  (when (eq *wal-lock* (wal-transaction-buffers-lock *wal-transaction-buffers*))
    *wal-transaction-buffers*))

(defun wal-take-recycled-dirty-page (&optional (pool *wal-dirty-page-recycle-pool*))
  "Take exclusive ownership of a retired staging page, if available."
  (when (and pool (plusp (fill-pointer pool)))
    (prog1 (vector-pop pool)
      (setf (aref pool (fill-pointer pool)) nil))))

(defun wal-init-private-page ()
  "Initialize a new page, reusing a retired staging buffer when available.
The caller owns the cleared page until it hands it to BUF-WRITE."
  (let ((page (wal-take-recycled-dirty-page)))
    (if page (page-init page) (page-init))))

(defun wal-copy-reusable-dirty-page (page &optional fallback-pool)
  "Copy a caller workspace, reusing a retired staging buffer when available."
  (let ((buffer (or (wal-take-recycled-dirty-page)
                    (wal-take-recycled-dirty-page fallback-pool))))
    (copy-private-page page buffer)))

(defun wal-recycle-retired-dirty-page (page &optional exclusive-p)
  "Keep a retired page when the pool has room and no reader can hold it.
EXCLUSIVE-P requires a private vector, either an unpublished page or
a staging buffer whose bytes have already reached spill storage."
  (let ((pool *wal-dirty-page-recycle-pool*))
    (when (and pool (< (fill-pointer pool) (array-total-size pool))
               (or exclusive-p (not (buf-page-borrowed-p page))))
      (vector-push page pool)))
  (values))

(defstruct wal-insert-spill-buffer
  relfilenode
  reference
  page)

(defvar *wal-insert-spill-buffer* nil
  "Private last spilled heap page for an INSERT SELECT target.")

(defun wal-transfer-dirty-slot (spool slot bytes operation &optional (start 0))
  "Transfer one dirty page in its owner's accounting domain.
Slot reuse incurs no growth charge. Use positional I/O throughout this spool
so a page can go directly into a WAL payload without resetting a stream cursor."
  (call-with-wal-spool-owner
   spool
   (lambda ()
     (let ((write-p (ecase operation
                      (:read nil)
                      (:rewrite t)
                      (:extend (query-temp-account-space (logical-spool-path spool) +blcksz+) t))))
       (unless (= +blcksz+ (port-transfer-file-bytes (sb-sys:fd-stream-fd (logical-spool-stream spool))
                                                     bytes +blcksz+ (* slot +blcksz+) write-p start))
         (error "truncated dirty page scratch"))))))

(defun wal-dirty-new-reference (key page &optional recycling-mode (certified-zero-gap 0) redo-source)
  "Own PAGE in memory or an immutable scratch slot before publishing it.
T copies the workspace for a resident reference. :RECYCLE transfers a page
directly and permits recycling. NIL transfers it without recycling."
  (unless (= (length page) +blcksz+)
    (error 'wal-dirty-store-error :cause "invalid dirty page size"))
  (sb-sys:without-interrupts
    (when (and *wal-dirty-store*
               (wal-dirty-store-spool *wal-dirty-store*)
               (logical-spool-closed-p (wal-dirty-store-spool *wal-dirty-store*)))
      (wal-dirty-close-empty-store))
    (let ((store (or *wal-dirty-store* (setf *wal-dirty-store* (make-wal-dirty-store)))))
      ;; Keep room for visibility pages while old and replacement versions
      ;; coexist in a page batch. Small budgets reserve proportionally less.
      (if (< (wal-dirty-store-resident store)
             (- *wal-dirty-resident-limit-pages*
                (if (eq (second key) :visibility)
                    0
                    (min +wal-dirty-visibility-reserve-pages+
                         (floor *wal-dirty-resident-limit-pages* 8)))))
          (let ((resident (if (and recycling-mode (not (eq recycling-mode :recycle)))
                              (wal-copy-reusable-dirty-page page)
                              page)))
            (incf (wal-dirty-store-resident store))
            (make-wal-dirty-reference :store store :key key :backing resident :redo-source redo-source
                                      :checksum (when (wal-heap-claim-p redo-source) (wal-dirty-checksum key resident))
                                      :certified-zero-gap certified-zero-gap
                                      :recyclable-p (not (null recycling-mode))))
          (handler-case
              (let* ((spool (wal-dirty-ensure-spool store))
                     (free (wal-dirty-store-free-slots store))
                     (slot (if free (pop (wal-dirty-store-free-slots store))
                               (prog1 (wal-dirty-store-next-slot store)
                                 (incf (wal-dirty-store-next-slot store)))))
                     (checksum (wal-dirty-checksum key page)))
                (wal-transfer-dirty-slot spool slot page (if free :rewrite :extend))
                (incf (wal-dirty-store-disk-refs store))
                (let ((reference (make-wal-dirty-reference :store store :key key :backing slot :checksum checksum
                                                           :redo-source redo-source
                                                           :certified-zero-gap certified-zero-gap))
                      (buffer *wal-insert-spill-buffer*))
                  (when (eq recycling-mode :recycle)
                    (if (and buffer (eq (second key) :main)
                             (eql (first key) (wal-insert-spill-buffer-relfilenode buffer)))
                        (progn
                          (when (wal-insert-spill-buffer-page buffer)
                            (wal-recycle-retired-dirty-page (wal-insert-spill-buffer-page buffer) t))
                          (setf (wal-insert-spill-buffer-reference buffer) reference
                                (wal-insert-spill-buffer-page buffer) page))
                        (wal-recycle-retired-dirty-page page t)))
                  reference))
            (error (condition) (error 'wal-dirty-store-error :cause condition)))))))

(defun wal-dirty-fill-spilled-page (key reference destination start)
  "Read and validate the spill slot directly into a private destination span."
  (handler-case
      (let ((spool (wal-dirty-store-spool (wal-dirty-reference-store reference))))
        (wal-transfer-dirty-slot spool (wal-dirty-reference-slot reference) destination :read start)
        (unless (= (wal-dirty-checksum key destination start) (wal-dirty-reference-checksum reference))
          (error "dirty page scratch checksum mismatch"))
        destination)
    (error (condition) (error 'wal-dirty-store-error :cause condition))))

(defun wal-dirty-read-reference (key reference &optional reuse-retired-page-p scratch)
  "Read a validated transient page without retaining another resident copy.
SCRATCH is an optional private page for spilled bytes. Without it,
REUSE-RETIRED-PAGE-P lets an owned read take a buffer from the pool."
  (if (not (wal-dirty-reference-p reference))
      reference
      (progn
        (unless (equal key (wal-dirty-reference-key reference))
          (error 'wal-dirty-store-error :cause "scratch page key mismatch"))
        (or (wal-dirty-reference-page reference)
            (wal-dirty-fill-spilled-page
             key reference (or scratch (and reuse-retired-page-p (wal-take-recycled-dirty-page))
                               (make-page))
             0)))))

(defun wal-dirty-release-reference (reference)
  "Release REFERENCE. Shared reusable copies retire under the WAL lock."
  (when (wal-dirty-reference-p reference)
    (let ((store (wal-dirty-reference-store reference))
          (page (wal-dirty-reference-page reference)))
      (if page
          (progn
            (decf (wal-dirty-store-resident store))
            (when (wal-dirty-reference-recyclable-p reference)
              (wal-recycle-retired-dirty-page page)))
          (progn
            (decf (wal-dirty-store-disk-refs store))
            (push (wal-dirty-reference-slot reference) (wal-dirty-store-free-slots store))))))
  (values))

(declaim (ftype function wal-note-page-xid-under-lock))

(defvar *wal-page-cache-extents* nil
  "Active dirty map and its per-relation fork lengths, built under the primary WAL lock.
Only new keys can extend a fork. Removal and owner handoff discard the index.")

(defun wal-index-page-extent (extents key)
  "Record the high block of one active page. Sparse writes can skip blocks."
  (destructuring-bind (node fork block) key
    (let ((entry (assoc fork (gethash node extents))))
      (cond ((null entry) (push (cons fork (1+ block)) (gethash node extents)))
            ((>= block (cdr entry)) (setf (cdr entry) (1+ block)))))))

(defun wal-note-cache-insertion (map key old)
  (when (and (null old) (eq map (car *wal-page-cache-extents*))
             (wal-transaction-buffers-under-lock))
    (wal-index-page-extent (cdr *wal-page-cache-extents*) key)))

(defun wal-active-fork-extent (node fork)
  "Return the active dirty extent or NIL to scan a small or private map.
Keep the disk count independent, as in smgrnblocks. A private page batch can
abort and pending owners can retire, so neither belongs in this index."
  (when (and (>= (hash-table-count *wal-page-cache*) 64)
             (wal-transaction-buffers-under-lock))
    (unless (eq *wal-page-cache* (car *wal-page-cache-extents*))
      (let ((extents (make-hash-table)))
        (maphash (lambda (key reference)
                   (declare (ignore reference))
                   (wal-index-page-extent extents key))
                 *wal-page-cache*)
        (setf *wal-page-cache-extents* (cons *wal-page-cache* extents))))
    (or (cdr (assoc fork (gethash node (cdr *wal-page-cache-extents*)))) 0)))

(defun wal-dirty-install-page (key page &optional recycling-mode (certified-zero-gap 0) redo-source)
  "Publish a complete reference and transfer its ownership without interruption."
  (sb-sys:without-interrupts
    (wal-revoke-clean-token-under-lock)
    (handler-case
        (let* ((reference (wal-dirty-new-reference key page recycling-mode certified-zero-gap redo-source))
               (map (if *wal-page-batch* *wal-page-batch* *wal-page-cache*))
               (old (gethash key map))
               (installed nil))
          (unwind-protect
               (progn
                 (note-wal-page-change key)
                 (wal-note-page-xid-under-lock key)
                 (setf (gethash key map) reference
                       installed t)
                 (wal-note-cache-insertion map key old)
                 (wal-dirty-release-reference old))
            (unless installed (wal-dirty-release-reference reference))))
      (wal-dirty-store-error (condition) (error condition))
      (error (condition) (error 'wal-dirty-store-error :cause condition))))
  (values))

(defun wal-remove-dirty-pages (pages contributors relfilenodes)
  "Retire the selected relations, or the whole map for NIL.
MAPHASH permits removal of its current entry. Retire each reference before
resetting the empty map so later scans of a reused SBCL hash table do not
walk the vacant slots left by a bulk build."
  (when (eq pages (car *wal-page-cache-extents*))
    (setf *wal-page-cache-extents* nil))
  (when (plusp (hash-table-count pages))
    (maphash (lambda (key reference)
               (when (or (null relfilenodes) (member (first key) relfilenodes :test #'eql))
                 (sb-sys:without-interrupts
                   (handler-case
                       (progn
                         (note-wal-page-change key)
                         (remhash key pages)
                         (when (hash-table-p contributors) (remhash key contributors))
                         (wal-dirty-release-reference reference))
                     (error (condition) (error 'wal-dirty-store-error :cause condition))))))
             pages)
    (when (zerop (hash-table-count pages))
      (sb-sys:without-interrupts
        (handler-case (clrhash pages)
          (error (condition) (error 'wal-dirty-store-error :cause condition))))))
  (values))

(defun wal-dirty-close-empty-store ()
  "Release scratch after the last shared, private or pending reference disappears.
Scratch can span publications. Keep the store until its spool cleanup resolves,
so a closed spool is retried before a new store can be used."
  (sb-sys:without-interrupts
    (when (and *wal-dirty-store*
               (zerop (wal-dirty-store-resident *wal-dirty-store*))
               (zerop (wal-dirty-store-disk-refs *wal-dirty-store*)))
      (handler-case
          (let ((spool (wal-dirty-store-spool *wal-dirty-store*)))
            (when spool
              (wal-close-owned-spool spool))
            (setf *wal-dirty-store* nil))
        (error (condition) (error 'wal-dirty-store-error :cause condition)))))
  (values))

(defun wal-clean-token-under-lock ()
  "Issue one identity per clean interval for both heap and index reads.
The first dirty install revokes it, even in a batch that later rolls back."
  (declare (special *wal-pending-page-publication* *wal-pending-page-publication-tail*))
  (when (and *wal-ready* (not *wal-page-batch*) (not (recovery-in-progress-p))
             (zerop (hash-table-count *wal-page-cache*))
             (not *wal-pending-page-publication*) (not *wal-pending-page-publication-tail*))
    (unless (eq *wal-page-cache* (car *wal-clean-read-token*))
      (let ((token (list *wal-page-cache* t)))
        (sb-thread:barrier (:write))
        (setf *wal-clean-read-token* token)))
    *wal-clean-read-token*))

(defun wal-visible-page-reference-under-lock (key)
  (or (and *wal-page-batch* (gethash key *wal-page-batch*))
      (gethash key *wal-page-cache*)
      (wal-pending-page-reference key)))

(defun wal-visible-page-under-lock (relfilenode block fork &optional reuse-retired-page-p)
  "Read the newest private, shared or pending page, falling back to disk.
Caller holds *WAL-LOCK*. The second value is true when the page is shared.
REUSE-RETIRED-PAGE-P allows an owned read of a spilled page to reuse a retired vector."
  (let* ((key (wal-page-key relfilenode block fork))
         (reference (wal-visible-page-reference-under-lock key))
         (buffer *wal-insert-spill-buffer*))
    ;; Lookup and spill validation borrow the key without retaining it.
    (declare (dynamic-extent key))
    (cond
      ((and reference reuse-retired-page-p buffer
            (eq reference (wal-insert-spill-buffer-reference buffer))
            (equal key (wal-dirty-reference-key reference)))
       ;; Publication still reads and validates the spill slot.
       (values (wal-copy-reusable-dirty-page (wal-insert-spill-buffer-page buffer)) nil))
      (reference
       (values (wal-dirty-read-reference key reference reuse-retired-page-p)
               (or (not (wal-dirty-reference-p reference))
                   (not (null (wal-dirty-reference-page reference))))))
      (t
       (let* ((buffers (and reuse-retired-page-p (wal-transaction-buffers-under-lock)))
              (primary (when buffers (wal-transaction-buffers-pages buffers)))
              ;; Only the primary WAL lock may draw from either pool here.
              ;; Preserve local scratch for dirty copies and spill reads until
              ;; the primary pool runs out. Return unused pages to their source.
              (pool (if (and primary (plusp (fill-pointer primary)))
                        primary
                        (and buffers *wal-dirty-page-recycle-pool*)))
              (scratch (wal-take-recycled-dirty-page pool))
              (page (smgr-read-wal-visible relfilenode block fork *wal-storage-incarnation* scratch)))
         (when (and scratch (not (eq page scratch))) (vector-push scratch pool))
         (values page nil))))))

(defun wal-page-write-contributors (xids dirty)
  "Extend the immutable contributor list for the current page write.
Return the same list when it already covers the writer and all required
markers, so a private byte edit can preserve the page's bookkeeping."
  (let ((xid (and *backend* (backend-xid *backend*))))
    (when (and dirty (not (member 1 xids :test #'eql))) (pushnew 0 xids :test #'eql))
    (pushnew 1 xids :test #'eql)
    (unless (and *wal-row-page-write-p* xid (>= xid 3) (>= (logand xid #xffffffff) 3))
      (pushnew 0 xids :test #'eql))
    (when xid (pushnew xid xids :test #'eql))
    xids))

(defun wal-note-page-xid-under-lock (key)
  "Carry contributors from the visible dirty page into the new version.
The zero marker remains sticky for uncertified writes; XIDs are full XIDs."
  (multiple-value-bind (dirty prior)
      (cond ((and *wal-page-batch* (nth-value 1 (gethash key *wal-page-batch*)))
             (values t (gethash key *wal-page-batch-xids*)))
            ((nth-value 1 (gethash key *wal-page-cache*))
             (values t (gethash key *wal-page-cache-xids*)))
            (t (multiple-value-bind (reference present contributors)
                   (wal-pending-page-reference key)
                 (declare (ignore reference))
                 (values present contributors))))
    (setf (gethash key (if *wal-page-batch* *wal-page-batch-xids* *wal-page-cache-xids*))
          (wal-page-write-contributors prior dirty)))
  (values))

(defun wal-merge-page-xids (source destination)
  ;; Union includes marker 0, so a tainted batch stays tainted.
  (when source
    (maphash (lambda (key xids)
               (dolist (xid xids)
                 (pushnew xid (gethash key destination) :test #'eql)))
             source))
  (values))

(defmacro with-wal-page-state-lock (&body body)
  "Use the current page batch, or lock and fail-stop a damaged dirty store."
  `(if *wal-page-batch*
       (progn ,@body)
       (handler-case
           (with-observed-mutex (:wal-page (briefly-wait-for-mutex *wal-lock*))
             (handler-case (progn (wal-check-healthy) ,@body)
               (wal-dirty-store-error (condition)
                 (setf *wal-poisoned* t)
                 (error condition))))
         (wal-dirty-store-error (condition) (wal-fail-stop condition)))))

(defun wal-buffer-read (relfilenode block &optional (fork :main))
  (declare (special *wal-pending-page-publication*))
  (if (not *wal-ready*)
      (smgr-read relfilenode block fork)
      (with-wal-page-state-lock
        (multiple-value-bind (page shared-p)
            (wal-visible-page-under-lock relfilenode block fork t)
          (if shared-p
              (let ((buffers (and *wal-pending-page-publication* (wal-transaction-buffers-under-lock))))
                ;; Preserve maintenance scratch priority. Queued versions
                ;; can exhaust local pages before their predecessors retire.
                (wal-copy-reusable-dirty-page page (when buffers (wal-transaction-buffers-pages buffers))))
              page)))))

(defun wal-dirty-reference-insert-base-lsn (reference)
  (let ((hint (wal-dirty-reference-redo-source reference)))
    (if (integerp hint) hint 0)))

(defun wal-insert-base-lsn-under-lock (key page)
  "Return the stamped ancestor of a page read and extended in this batch.
Dirty staging clears the stamp, so follow the exact private or shared
version on a later insertion. A queued publication has its own new stamp
in the WAL record only. Discard the hint at that boundary."
  (let ((lsn (page-u64 page +pd-lsn-off+)))
    (if (plusp lsn)
        lsn
        (let ((prior (or (gethash key *wal-page-batch*) (gethash key *wal-page-cache*))))
          (if (wal-dirty-reference-p prior)
              (wal-dirty-reference-insert-base-lsn prior)
              0)))))

(defun wal-buffer-write (relfilenode block page &optional (fork :main) owned-p reusable-p (certified-zero-gap 0) heap-claim)
  (unless *wal-ready*
    (return-from wal-buffer-write (smgr-write relfilenode block page fork)))
  (let* ((key (wal-page-key relfilenode block fork))
         (insert-p (or (eq owned-p :insert-leaf) (eq owned-p :insert-heap)))
         (base (cond ((and insert-p *wal-page-batch* (eq fork :main))
                      (wal-insert-base-lsn-under-lock key page))
                     ((and heap-claim (eq fork :main) *wal-row-page-write-p*) heap-claim)))
         (dirty (wal-prepare-dirty-page page (or owned-p reusable-p))))
    (with-wal-page-state-lock
      (wal-dirty-install-page key dirty
                              (or reusable-p (and (or insert-p (eq owned-p :recycle)) :recycle))
                              certified-zero-gap base)))
  (wal-test-pause :after-page-stage)
  (values))

(defun wal-dirty-cache-handoff-ready-p (pages contributors replacement-pages replacement-contributors)
  "Check map identity and empty replacements before publishing a terminal owner."
  (and (eq *wal-page-cache* pages)
       (eq *wal-page-cache-xids* contributors)
       (hash-table-p replacement-pages) (zerop (hash-table-count replacement-pages))
       (hash-table-p replacement-contributors) (zerop (hash-table-count replacement-contributors))))

(defun wal-install-dirty-cache-replacement-under-lock (pages contributors)
  "Install the prevalidated replacements during the masked publication handoff."
  (wal-revoke-clean-token-under-lock)
  (setf *wal-page-cache-extents* nil
        *wal-page-cache* pages
        *wal-page-cache-xids* contributors
        *wal-pending-btree-split* nil)
  (values))

(defun wal-visible-nblocks-under-lock (relfilenode fork &optional (nblocks (smgr-nblocks relfilenode fork)))
  "Return the block count, including dirty pages, for this exact relation and fork."
  (flet ((count-map (map)
           (when map
             (maphash (lambda (key page)
                        (declare (ignore page))
                        (when (and (eql (first key) relfilenode)
                                   (eq (second key) fork))
                          (setf nblocks (max nblocks (1+ (third key))))))
                      map))))
    (declare (dynamic-extent #'count-map))
    (pg.wal-publication:wal-map-pending-publication-pages #'count-map)
    (let ((active (wal-active-fork-extent relfilenode fork)))
      (if active
          (setf nblocks (max nblocks active))
          (count-map *wal-page-cache*)))
    (count-map *wal-page-batch*))
  nblocks)

(defun wal-buffer-nblocks (relfilenode &optional (fork :main))
  (if (not *wal-ready*)
      (smgr-nblocks relfilenode fork)
      (with-wal-page-state-lock
        (wal-visible-nblocks-under-lock relfilenode fork))))

(defun wal-buffer-has-at-least-nblocks-p (relfilenode minimum fork)
  "Check a lower bound on the visible extent before walking dirty maps."
  (if (not *wal-ready*)
      (>= (smgr-nblocks relfilenode fork) minimum)
      (with-wal-page-state-lock
        (let ((nblocks (smgr-nblocks relfilenode fork)))
          (or (>= nblocks minimum)
              (not (null (wal-visible-page-reference-under-lock
                          (wal-page-key relfilenode (1- minimum) fork))))
              (>= (wal-visible-nblocks-under-lock relfilenode fork nblocks) minimum))))))

(defun wal-buffer-extend (relfilenode page &optional (fork :main) owned-p)
  (if (not *wal-ready*)
      (smgr-extend relfilenode page fork)
      (with-wal-page-state-lock
        (let* ((block (wal-visible-nblocks-under-lock relfilenode fork))
               (key (wal-page-key relfilenode block fork))
               (dirty (wal-prepare-dirty-page page owned-p)))
          (wal-dirty-install-page key dirty)
          (unless *wal-page-batch* (wal-test-pause :after-page-stage))
          block))))

(defmacro with-wal-page-batch (&body body)
  "Stage related page edits privately and publish them together on success.
Only the outer batch runs :ON-PUBLISH, after installing references and before
releasing predecessors, under the WAL lock with interrupts masked. The form
must be non-signalling. Nested callers must stage a complete replacement."
  (let ((publication (when (eq (first body) :on-publish)
                       (prog1 (second body) (setf body (cddr body)))))
        (scratch (gensym "BATCH-SCRATCH-"))
        (pages (gensym "BATCH-PAGES-"))
        (contributors (gensym "BATCH-CONTRIBUTORS-"))
        (published (gensym "BATCH-PUBLISHED-")))
    `(if *wal-page-batch*
         (progn ,@body)
         (handler-case
             (with-observed-mutex (:wal-page *wal-lock*)
               (handler-case
                   (let* ((,scratch *wal-page-batch-scratch*)
                          (,pages (or (car ,scratch) (make-wal-page-map 4)))
                          (,contributors (or (cdr ,scratch) (make-wal-page-map 4))))
                     (wal-check-healthy)
                     (when ,scratch
                       (setf (car ,scratch) nil (cdr ,scratch) nil))
                     (multiple-value-prog1
                         (let ((*wal-page-batch* ,pages)
                               (*wal-page-batch-xids* ,contributors)
                               (*wal-page-batch-split* nil)
                               (,published nil))
                           (unwind-protect
                                (multiple-value-prog1
                                    (progn ,@body)
                                  (sb-sys:without-interrupts
                                    (handler-case
                                        (let ((replaced nil))
                                          ;; Staging retained the prevailing contributors and
                                          ;; added this write's XID under the same WAL lock.
                                          (maphash
                                           (lambda (key reference)
                                             (let ((old (gethash key *wal-page-cache*)))
                                               (when old (push old replaced))
                                               ;; An exceptional exit after this point fences WAL;
                                               ;; keep both old and new handles owned until shutdown.
                                               (setf ,published t
                                                     (gethash key *wal-page-cache*) reference)
                                               (wal-note-cache-insertion *wal-page-cache* key old)
                                               (multiple-value-bind (xids present) (gethash key *wal-page-batch-xids*)
                                                 (when present (setf (gethash key *wal-page-cache-xids*) xids)))))
                                           *wal-page-batch*)
                                          ,@(when publication (list publication))
                                          (clrhash *wal-page-batch*)
                                          (dolist (old replaced) (wal-dirty-release-reference old))
                                          (when *wal-page-batch-split*
                                            (setf *wal-pending-btree-split* t)))
                                      (error (condition)
                                        (setf *wal-poisoned* t)
                                        (error 'wal-dirty-store-error :cause condition)))))
                             (sb-sys:without-interrupts
                               (handler-case
                                   (progn
                                     (unless ,published
                                       (maphash (lambda (key reference)
                                                  (declare (ignore key))
                                                  (wal-dirty-release-reference reference))
                                                *wal-page-batch*))
                                     (wal-dirty-close-empty-store))
                                 (wal-dirty-store-error (condition) (error condition))
                                 (error (condition)
                                   (error 'wal-dirty-store-error :cause condition))))))
                       ;; Reuse only small maps after publication and cleanup succeeded.
                       (when (and ,scratch
                                  (<= (max (hash-table-size ,pages)
                                           (hash-table-size ,contributors))
                                      64))
                         (clrhash ,contributors)
                         (setf (car ,scratch) ,pages (cdr ,scratch) ,contributors))))
                 (wal-dirty-store-error (condition)
                   (setf *wal-poisoned* t)
                   (error condition))))
           (wal-dirty-store-error (condition) (wal-fail-stop condition))))))

(defun wal-mark-btree-split ()
  (when *wal-page-batch*
    (setf *wal-page-batch-split* t))
  (values))

(defun wal-forget-relation (relfilenode)
  (when *wal-ready*
    (with-wal-page-state-lock
      (wal-require-no-pending-page-publication)
      (wal-clear-page-cache (list relfilenode))))
  (values))

(defun wal-page-images (&optional excluded-relfilenodes)
  "Return detached images in storage order. Callers may edit the bytes and
XID lists while staged and pending versions share immutable contributors."
  (let ((images '()))
    (maphash (lambda (key page)
               (unless (member (first key) excluded-relfilenodes :test #'eql)
                 (let ((xids (gethash key *wal-page-cache-xids*)))
                   (push (make-wal-page-image
                          :relfilenode (first key) :fork (second key) :block (third key)
                          :page (copy-private-page (wal-dirty-read-reference key page))
                          :xids (loop for xid in xids when (>= xid 3) collect xid)
                          :provenance (cond ((member 0 xids :test #'eql) :maintenance)
                                            ((member 1 xids :test #'eql) :row)
                                            (t :unknown)))
                         images))))
             *wal-page-cache*)
    (sort images
          (lambda (a b)
            (cond ((/= (wal-page-image-relfilenode a)
                       (wal-page-image-relfilenode b))
                   (< (wal-page-image-relfilenode a)
                      (wal-page-image-relfilenode b)))
                  ((/= (wal-page-fork-id (wal-page-image-fork a))
                       (wal-page-fork-id (wal-page-image-fork b)))
                   (< (wal-page-fork-id (wal-page-image-fork a))
                      (wal-page-fork-id (wal-page-image-fork b))))
                  (t (< (wal-page-image-block a)
                        (wal-page-image-block b))))))))

(defun wal-primary-page-keys (&optional excluded-relfilenodes)
  "Plan a deterministic cache traversal without copying page contents."
  (let ((keys nil))
    (maphash (lambda (key page)
               (declare (ignore page))
               (unless (member (first key) excluded-relfilenodes :test #'eql)
                 (push key keys)))
             *wal-page-cache*)
    (sort keys
          (lambda (a b)
            (cond ((/= (first a) (first b)) (< (first a) (first b)))
                  ((/= (wal-page-fork-id (second a)) (wal-page-fork-id (second b)))
                   (< (wal-page-fork-id (second a)) (wal-page-fork-id (second b))))
                  (t (< (third a) (third b))))))))

(defun wal-primary-page-key-image-size (key)
  (let* ((xids (gethash key *wal-page-cache-xids*))
         (size (+ 12 +blcksz+ 4 (* 8 (count-if (lambda (xid) (>= xid 3)) xids)))))
    (when (> (+ +wal-header-size+ 4 size) +wal-segment-size+)
      (error "WAL page image has too many transaction contributors"))
    size))

(defconstant +wal-transaction-images-per-record+ 16
  "Keep full transaction records near 128 KiB so successive commits can
reuse their payloads even when the number of modified pages varies.")

(defun map-wal-primary-page-key-chunks (keys function &optional transaction-p)
  "Visit bounded chunks for WAL and pressure sizing in order.
TRANSACTION-P selects the smaller transaction record limit. The header and
contributor data count toward the segment limit in both modes. Pressure
projection must use the same limits as publication.
The final chunk shares KEYS. FUNCTION must treat the lists as read only."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (let ((start keys) (count 0) (bytes 0)
                     (limit (if transaction-p +wal-transaction-images-per-record+ +wal-max-page-images-per-record+)))
    (loop for tail on keys
          for size = (wal-primary-page-key-image-size (first tail))
          do (when (and (plusp count)
                        (or (>= count limit)
                            (> (+ +wal-header-size+ 4 bytes size) +wal-segment-size+)))
               (funcall function (ldiff start tail) bytes)
               (setf start tail count 0 bytes 0))
             (incf count)
             (incf bytes size))
    (when start (funcall function start bytes)))
  (values))

(defun wal-primary-preflight-page-keys (keys)
  "Reject a too-large individual image before the batch begins."
  (dolist (key keys) (wal-primary-page-key-image-size key))
  (values))

(defun wal-segment-and-offset (lsn)
  (floor lsn +wal-segment-size+))

(define-condition wal-input-validation-error (simple-error) ())

(defun wal-invalid-input (control &rest arguments)
  (error 'wal-input-validation-error
         :format-control control
         :format-arguments arguments))

(defun wal-require-ordinary-record-type (type)
  "EOR needs a verified timeline transition, not ordinary batch/progress handling."
  (when (= type +wal-record-end-of-recovery+)
    (wal-invalid-input "end-of-recovery requires a verified timeline transition")))

(defvar *wal-fail-stop-cause-cell* nil
  "Dynamically bound cell retaining the first fail-stop cause in an operation.")

(defun wal-fail-stop (condition)
  "Poison WAL, retain CONDITION on this backend, and request fast shutdown.
Re-signal CONDITION after requesting shutdown."
  (when (and *wal-fail-stop-cause-cell* (not (car *wal-fail-stop-cause-cell*)))
    (setf (car *wal-fail-stop-cause-cell*) condition))
  (setf *wal-poisoned* t)
  (when (fboundp 'note-backend-wal-failure)
    (funcall 'note-backend-wal-failure condition))
  (when (fboundp 'request-fast-shutdown)
    (ignore-errors (funcall (symbol-function 'request-fast-shutdown))))
  (error condition))

(defvar *wal-writer-defers-fail-stop-p* nil
  "True while the primary WAL writer runs a cycle under reload exclusion.")

(defun signal-wal-publication-failure (condition)
  "Poison WAL immediately and preserve the original error.
The writer must leave the reload lock and record its failure before
FINISH-PRIMARY-WAL-WRITER can request shutdown through WAL-FAIL-STOP."
  (when *wal-writer-defers-fail-stop-p*
    (setf *wal-poisoned* t)
    (error condition))
  (wal-fail-stop condition))

(defvar *physical-slot-cold-cleanup-owner* nil
  "First backend requiring cold slot reconciliation. Set under the WAL mutex
and observed by admission without taking the WAL mutex.")

(defun wal-check-healthy ()
  (when *wal-poisoned*
    (error "WAL I/O previously failed; refusing further WAL operations"))
  (values))

(defmacro with-wal-critical (&body body)
  "Hold the WAL mutex while BODY publishes shared state.
Waiting for the mutex is interruptible unless the caller already masks interrupts.
Once acquired, mask interrupts through body execution, error recording and mutex
release. Clean preflight validation errors propagate without poisoning. If WAL
is already poisoned, validation also triggers fail-stop after release; other
errors do likewise. Nonlocal exits need a publication fence. Legacy append and
flush I/O can themselves call fail-stop while the mutex is held."
  (let ((failure (gensym "FAILURE-"))
        (condition (gensym "CONDITION-"))
        (mutex (gensym "MUTEX-"))
        (held (gensym "HELD-"))
        (acquired (gensym "ACQUIRED-"))
        (releasing (gensym "RELEASING-")))
    `(let ((,failure nil) (,mutex *wal-lock*) (,held nil))
       (sb-sys:without-interrupts
         (unwind-protect
              (with-lock-observation (,acquired ,releasing :wal-publish)
                (unwind-protect
                     (progn
                       (sb-sys:allow-with-interrupts
                         (setf ,held (sb-thread:grab-mutex ,mutex)))
                       (,acquired)
                       (handler-case
                           (progn (wal-check-healthy) ,@body)
                         (wal-input-validation-error (,condition)
                           (when *wal-poisoned* (setf ,failure ,condition))
                           (error ,condition))
                         (error (,condition)
                           (setf ,failure ,condition *wal-poisoned* t)
                           (error ,condition))))
                  (when ,held
                    (,releasing)
                    (sb-thread:release-mutex ,mutex))))
           (when ,failure (signal-wal-publication-failure ,failure)))))))

(defmacro with-wal-publication-fence ((begin-publication) &body body)
  "Fence publication begun by BEGIN-PUBLICATION through completion of BODY.
After publication begins, an incomplete body poisons WAL before releasing its
lock. Fence cleanup fail-stops after release on an error or nonlocal exit.
Legacy append and flush I/O handlers may fail-stop earlier
while WAL is held. Retain the first error even if cleanup fails. Mask interrupts
during cleanup, and keep backend termination from replacing a latched WAL failure."
  (let ((started (gensym "STARTED-"))
        (complete (gensym "COMPLETE-"))
        (body-complete (gensym "BODY-COMPLETE-"))
        (failure (gensym "FAILURE-"))
        (condition (gensym "CONDITION-"))
        (record (gensym "RECORD-")))
    `(let ((,started nil) (,complete nil) (,body-complete nil) (,failure nil))
       (flet ((,begin-publication () (setf ,started t))
              (,record (,condition)
                (when (and ,started (not ,failure))
                  (setf ,failure ,condition))))
         (sb-sys:without-interrupts
           (unwind-protect
                (handler-bind ((error #',record))
                  (multiple-value-prog1
                      (sb-sys:allow-with-interrupts
                        (with-wal-critical
                          (unwind-protect
                               (handler-bind ((error #',record))
                                 (multiple-value-prog1 (progn ,@body)
                                   (setf ,body-complete t)))
                            (when (and ,started (not ,body-complete))
                              (setf *wal-poisoned* t)))))
                    (setf ,complete t)))
             (when (and ,started (not ,complete))
               (signal-wal-publication-failure
                (or ,failure
                    (make-condition 'simple-error
                                    :format-control "WAL publication exited before completion"
                                    :format-arguments nil))))))))))

(defun wal-replace-storage-incarnation ()
  "Check debt and rotate identity under WAL lock.
The caller must already exclude writers for the whole storage adoption; this
short check alone cannot do so."
  (with-wal-publication-fence (begin-publication)
    (wal-replace-storage-incarnation-under-lock #'begin-publication)))

(defun wal-record-start-after (cursor length)
  "Plan native rotation without changing insertion state."
  (unless (and (typep cursor '(unsigned-byte 64))
               (integerp length) (<= 1 length +wal-segment-size+))
    (error "invalid native WAL record position or length"))
  (multiple-value-bind (segment offset) (wal-segment-and-offset cursor)
    (if (> (+ offset length) +wal-segment-size+)
        (* (1+ segment) +wal-segment-size+) cursor)))

(defun wal-next-record-start (length)
  (wal-record-start-after *wal-end-lsn* length))

(declaim (ftype function wal-record-primary-archive-rotation))

(defun wal-note-primary-archive-rotation (next-segment)
  (when (and (plusp *wal-end-lsn*) (startup-primary-wal-archive-enabled-p))
    (let ((previous (floor (1- *wal-end-lsn*) +wal-segment-size+)))
      (when (< previous next-segment)
        (handler-case (wal-record-primary-archive-rotation previous *wal-end-lsn*)
          (error (condition)
            (warn "could not record archive proof for WAL segment ~a: ~a" previous condition)))))))

(defun wal-open-output (segment)
  (unless (eql segment *wal-output-segment*)
    (when *wal-output-stream*
      ;; Rotation can happen in the middle of a commit batch. Make every
      ;; previous segment and its directory entry durable before opening a
      ;; later segment. The final segment is flushed once the batch's
      ;; commit/catalog record has been appended.
      (wal-sync-output-bytes *wal-output-stream* *wal-new-segments*)
      (wal-note-explicit-write)
      (setf *wal-new-segments* nil)
      (close *wal-output-stream*)
      (setf *wal-output-stream* nil))
    (wal-note-primary-archive-rotation segment)
    (let* ((path (wal-segment-path segment))
           (newp (not (probe-file path))))
      (setf *wal-output-stream*
            (open path :direction :output
                       :element-type '(unsigned-byte 8)
                       :if-exists :append :if-does-not-exist :create)
            *wal-output-segment* segment)
      (when newp (pushnew segment *wal-new-segments* :test #'eql))))
  *wal-output-stream*)

(defun wal-append-record (type xid payload &optional (payload-start 0) (payload-end (length payload))
                                             owned-prefix-p prefix)
  "OWNED-PREFIX-P grants the encoder the header-sized prefix of PAYLOAD until append returns.
Alternatively, PREFIX supplies the initial payload bytes before the borrowed slice."
  (declare (ftype function call-with-backend-io-wait))
  (pg.wal-publication:wal-check-publication-append)
  (wal-require-ordinary-record-type type)
  (wal-check-healthy)
  (handler-case
      (let* ((length (+ +wal-header-size+ (length prefix) (- payload-end payload-start)))
             (start (wal-next-record-start length))
             (segment (floor start +wal-segment-size+))
             (offset (mod start +wal-segment-size+))
             (split-p (or prefix
                          (and (not owned-prefix-p)
                               (= type +wal-record-pages+)
                               (>= length (* 8 +blcksz+)))))
             (record (cond (owned-prefix-p
                            (assert (and (null prefix) (= payload-start +wal-header-size+)))
                            (wal-seal-record payload type xid start length))
                           (split-p
                            (wal-encode-record-header type xid start length payload payload-start payload-end prefix))
                           (t (wal-encode-record type xid start payload payload-start payload-end))))
             (stream (wal-open-output segment)))
        (unless (= (or (file-position stream) offset) offset)
          (error "WAL segment ~a is not positioned at offset ~a" segment offset))
        (call-with-backend-io-wait
         :wal-write
         (lambda ()
           (write-sequence record stream :end (if split-p (length record) length))
           (when split-p
             (write-sequence payload stream :start payload-start :end payload-end))))
        (setf *wal-end-lsn* (+ start length))
        (charge-statement-resource statement-resource-usage-wal-records)
        (note-storage-event :wal-bytes length)
        (charge-statement-resource statement-resource-usage-wal-bytes length)
        (values *wal-end-lsn* (wal-u32 record 28)))
    (error (condition)
      (signal-wal-publication-failure condition))))

(defun wal-sync-output-bytes (stream sync-names)
  "Make WAL bytes/names durable without advancing any control-file claim."
  (declare (ftype function call-with-backend-io-wait))
  (when stream
    (call-with-backend-io-wait :wal-write (lambda () (finish-output stream))))
  (when (or stream sync-names)
    (call-with-backend-io-wait
     :wal-sync
     (lambda ()
       (when stream (fsync-stream stream))
       (when sync-names (fsync-directory (wal-directory)))))))

(declaim (ftype function notify-primary-wal-writer-async-under-lock))

(defun wal-writer-position-end-under-lock (position)
  "Return the current-epoch end LSN, or zero for an absent or stale position."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (if (and position
           (eq *wal-storage-incarnation* (wal-writer-position-incarnation position))
           (eql *wal-insert-timeline* (wal-writer-position-timeline position)))
      (progn
        (unless (<= (wal-writer-position-end position) *wal-end-lsn*)
          (wal-invalid-input "writer position is past inserted WAL"))
        (wal-writer-position-end position))
      0))

(defun wal-explicit-written-lsn ()
  "Return the explicit write frontier, at least as far as durable WAL."
  (max *wal-durable-lsn*
       (wal-writer-position-end-under-lock *wal-explicit-write-frontier*)))

(defun wal-current-written-lsn-under-lock ()
  "Observe WAL passed to the kernel, including writes from a full stream buffer."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (let ((completed (wal-explicit-written-lsn)))
    (if *wal-output-stream*
        (let ((offset (sb-posix:lseek (sb-sys:fd-stream-fd *wal-output-stream*)
                                      0 sb-posix:seek-cur)))
          (if (plusp offset)
              (min *wal-end-lsn*
                   (max completed (+ (* *wal-output-segment* +wal-segment-size+) offset)))
              completed))
        completed)))

(defun wal-async-flush-lsn ()
  (wal-writer-position-end-under-lock *wal-async-flush-frontier*))

(defun wal-request-async-flush-under-lock (end)
  "Advance the current epoch's async flush request and check whether to wake the writer."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (unless (and (typep end '(unsigned-byte 64)) (<= end *wal-end-lsn*))
    (wal-invalid-input "async flush request is past inserted WAL"))
  (when (> end (wal-async-flush-lsn))
    (setf *wal-async-flush-frontier*
          (make-wal-writer-position *wal-storage-incarnation* *wal-insert-timeline* end))
    (notify-primary-wal-writer-async-under-lock end))
  (values))

(defun wal-note-explicit-write ()
  (setf *wal-explicit-write-frontier*
        (make-wal-writer-position
         *wal-storage-incarnation* *wal-insert-timeline* *wal-end-lsn*))
  (values))

(defun wal-write-core ()
  "Finish output through the current inserted end without claiming durability.
The whole stream is completed, which can exceed the selected background request."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (unless *wal-output-stream*
    (wal-invalid-input "background WAL write has no output stream"))
  (finish-output *wal-output-stream*)
  (wal-note-explicit-write))

(declaim (ftype function wal-read-control-fields wal-save-control-fields
                wal-save-durable-lsn wal-save-checkpoint-control))

(defun wal-flush-core ()
  "Sync WAL bytes and names, then durable control; caller supplies failure fences.
The sync covers the whole current inserted stream, possibly beyond the request."
  (wal-sync-output-bytes *wal-output-stream* *wal-new-segments*)
  (wal-note-explicit-write)
  (setf *wal-new-segments* '())
  (wal-test-pause :after-wal-bytes-flush)
  (wal-save-durable-lsn *wal-end-lsn*)
  (values))

(defun wal-flush ()
  (wal-check-healthy)
  (handler-case (wal-flush-core)
    (error (condition) (signal-wal-publication-failure condition))))

(defun wal-append-page-images (images)
  (labels ((append-chunk (chunk)
             (let* ((length (+ +wal-header-size+ (wal-page-payload-length chunk)))
                    (lsn (+ (wal-next-record-start length) length))
                    (payload (wal-encode-page-images chunk lsn)))
               (unless (= lsn (wal-append-record +wal-record-pages+ 0 payload))
                 (error "WAL page-image LSN changed while appending")))))
    (let ((chunk nil)
          (chunk-count 0)
          (chunk-bytes (+ +wal-header-size+ 4)))
      (dolist (image images)
        (let ((image-size (wal-page-image-encoded-size image)))
          (when (> (+ +wal-header-size+ 4 image-size) +wal-segment-size+)
            (error "WAL page image has too many transaction contributors"))
          (when (and chunk
                     (or (>= chunk-count +wal-max-page-images-per-record+)
                         (> (+ chunk-bytes image-size) +wal-segment-size+)))
            (append-chunk (nreverse chunk))
            (setf chunk nil chunk-count 0
                  chunk-bytes (+ +wal-header-size+ 4)))
          (push image chunk)
          (incf chunk-count)
          (incf chunk-bytes image-size)))
      (when chunk
        (append-chunk (nreverse chunk)))))
  images)

(defun wal-append-batch-start ()
  (let ((start (wal-next-record-start +wal-header-size+)))
    (wal-append-record +wal-record-batch-start+ 0
                       (make-array 0 :element-type '(unsigned-byte 8)))
    start))

(defun wal-encode-relation-reset (relfilenode fork)
  (unless (typep relfilenode '(integer 1 4294967295))
    (error "invalid relation reset identity"))
  (let ((payload (make-array 8 :element-type '(unsigned-byte 8) :initial-element 0)))
    (wal-set-u32 payload 0 relfilenode)
    (wal-set-u32 payload 4 (ecase fork (:main 0) (:visibility 1)))
    payload))

(defun wal-decode-relation-reset (record)
  (let ((payload (wal-record-payload record)))
    (unless (and (= (wal-record-version record) +wal-version+)
                 (= (length payload) 8)
                 (plusp (wal-u32 payload 0))
                 (<= (wal-u32 payload 4) 1)
                 (typep (wal-record-xid record) '(integer 3 18446744073709551615))
                 (>= (logand (wal-record-xid record) #xffffffff) 3))
      (error "invalid relation reset WAL record"))
    (list (wal-u32 payload 0) (if (zerop (wal-u32 payload 4)) :main :visibility))))

(defun wal-apply-relation-resets (resets)
  (dolist (reset resets)
    (smgr-reset-fork (first reset) (second reset)))
  (values))

(defun wal-discard-relation-pages-under-lock (relfilenodes)
  (when relfilenodes
    (wal-remove-dirty-pages *wal-page-cache* *wal-page-cache-xids* relfilenodes)
    (when *wal-page-batch*
      (wal-remove-dirty-pages *wal-page-batch* *wal-page-batch-xids* relfilenodes)))
  (values))

(defun wal-forget-xid-under-xid-lock (xid)
  "Remove XID's retained WAL position while the caller holds *XID-LOCK*."
  (remhash xid *wal-xid-first-lsn*)
  (values))

(defun wal-slot-record-xid-batch-under-wal-lock (xid first-lsn)
  (maphash (lambda (name slot)
             (declare (ignore name))
             (when (and (wal-logical-slot-p slot) (not (eq (wal-replication-slot-wal-status slot) :lost)))
               (let ((pending (wal-replication-slot-pending-xids slot)))
                 (unless (gethash xid pending)
                   (setf (gethash xid pending) (cons first-lsn nil))))))
           *wal-replication-slots*)
  (values))

(defun wal-slot-seed-active-xids-under-wal-lock (slot active-xids)
  (unless (wal-logical-slot-p slot) (return-from wal-slot-seed-active-xids-under-wal-lock (values)))
  (sb-thread:with-mutex (*xid-lock*)
    (dolist (xid active-xids)
      (let ((first-lsn (gethash xid *wal-xid-first-lsn*)))
        (when first-lsn
          (setf (gethash xid (wal-replication-slot-pending-xids slot))
                (cons first-lsn nil))))))
  (values))

(defun wal-slot-record-xid-commit-under-wal-lock (xid commit-lsn)
  (maphash (lambda (name slot)
             (declare (ignore name))
             (when (wal-logical-slot-p slot)
               (let ((entry (gethash xid (wal-replication-slot-pending-xids slot))))
                 (when entry (setf (cdr entry) commit-lsn)))))
           *wal-replication-slots*)
  (values))

(defun wal-record-active-page-contributor (xid batch-start-lsn)
  "Keep the earliest batch for an active contributor under the WAL and XID locks."
  (when (member xid *active-xids* :test #'eql)
    (let ((first-lsn (or (gethash xid *wal-xid-first-lsn*)
                         (setf (gethash xid *wal-xid-first-lsn*) batch-start-lsn))))
      (wal-slot-record-xid-batch-under-wal-lock xid first-lsn))))

(defun wal-record-page-xids-at-batch-start (images batch-start-lsn)
  "Retain the first batch position for each active page contributor in IMAGES.

Call with *WAL-LOCK* held. The WAL->XID order matches commit publication and
the snapshot boundary capture path. PostgreSQL's logical decoding similarly
keeps transaction state until commit records establish which changes belong to
the transaction (see SnapBuildCommitTxn and CreateInitDecodingContext)."
  (let ((xids (remove-duplicates
               (loop for image in images
                     append (wal-page-image-xids image))
               :test #'eql)))
    (when xids
      (sb-thread:with-mutex (*xid-lock*)
        (dolist (xid xids)
          (wal-record-active-page-contributor xid batch-start-lsn))))
    (values)))

(defun wal-primary-record-page-xids (keys batch-start-lsn)
  "Record each contributor once. A single writer needs no deduplication table."
  (let ((first-xid nil) (other-xids nil))
    (dolist (key keys)
      (dolist (xid (gethash key *wal-page-cache-xids*))
        (when (>= xid 3)
          (cond ((null first-xid) (setf first-xid xid))
                ((/= first-xid xid)
                 (unless other-xids (setf other-xids (make-hash-table :test #'eql)))
                 (setf (gethash xid other-xids) t))))))
    (when first-xid
      (sb-thread:with-mutex (*xid-lock*)
        (wal-record-active-page-contributor first-xid batch-start-lsn)
        (when other-xids
          (maphash (lambda (xid present)
                     (declare (ignore present))
                     (wal-record-active-page-contributor xid batch-start-lsn))
                   other-xids)))))
  (values))

(defun wal-apply-page-images (images &key split-p fault-on-first-write)
  (let ((paused nil))
    (loop for image in images
          do (smgr-write (wal-page-image-relfilenode image)
                         (wal-page-image-block image)
                         (wal-page-image-page image)
                         (wal-page-image-fork image))
             (when (and (not paused)
                        fault-on-first-write split-p
                        (or (and *wal-test-pause-relfilenode*
                                 (eql *wal-test-pause-relfilenode*
                                      (wal-page-image-relfilenode image))
                                 (plusp (wal-page-image-block image)))
                            (null *wal-test-pause-relfilenode*)))
               (setf paused t)
               (wal-test-pause :after-btree-split-page-write))))
  (values))

(defmacro with-wal-primary-page-spool ((spool &optional publication) &body body)
  "Close an abandoned SPOOL before a terminal attempt; retain attempted transaction owners."
  (let ((owner (or publication (gensym "PAGE-PUBLICATION-"))))
    `(call-with-wal-primary-page-spool
      (lambda (,spool ,owner)
        (declare (ignorable ,owner))
        ,@body))))

(defconstant +wal-primary-page-spool-prefix-size+ +wal-header-size+
  "Reserve the WAL header first, then reuse its bytes for spool version and end LSN.")

(defun wal-verify-page-receipt (bytes start end crc)
  "Match a complete page record to an address from a verified batch."
  (unless (and (= (- end start) (length bytes))
               (>= (length bytes) (+ +wal-header-size+ 4))
               (wal-record-header-valid-p bytes (wal-u16 bytes 4) start)
               (= (wal-u16 bytes 6) +wal-record-pages+)
               (= (length bytes) (wal-u32 bytes 8))
               (zerop (wal-u64 bytes 20))
               (= crc (wal-u32 bytes 28) (wal-record-crc32 bytes)))
    (wal-invalid-input "WAL page receipt mismatch at ~d" start))
  bytes)

(defun wal-read-primary-page-receipt (stream start end crc &optional buffer)
  "Read one local page record bound by its verified address and checksum.
The caller supplies append or completed-batch evidence, selects the
segment in that WAL scope, and keeps it retained. This reader never
repairs or truncates a segment."
  (let ((length (- end start))
        (offset (mod start +wal-segment-size+)))
    (unless (and (<= 0 start)
                 (<= (+ +wal-header-size+ 4) length (- +wal-segment-size+ offset)))
      (wal-invalid-input "invalid bounds for primary WAL page receipt at ~d" start))
    (let ((bytes (if (and buffer (= (length buffer) length))
                     buffer
                     (make-array length :element-type '(unsigned-byte 8)))))
      (unless (and (file-position stream offset)
                   (= (read-sequence bytes stream) length))
        (wal-invalid-input "short read of primary WAL page receipt at ~d" start))
      (wal-verify-page-receipt bytes start end crc))))

(defvar *wal-certified-page-gaps-p* t
  "Omit verified zero gaps from maintenance and small INSERT images.")

(declaim (inline wal-certified-page-gap))

(defun wal-certified-page-gap (reference)
  (if (wal-dirty-reference-p reference)
      (wal-dirty-reference-certified-zero-gap reference)
      0))

(defun wal-page-gap-savings (keys)
  "Each omitted zero interval costs four bytes for its position and length."
  (loop for key in keys
        for gap = (wal-certified-page-gap (gethash key *wal-page-cache*))
        when (> gap 4) sum (- gap 4)))

(defun wal-copy-page-without-gap (payload start page offset lower gap)
  "Emit the native gap descriptor and the page bytes on either side."
  (page-set-u16 payload start lower)
  (page-set-u16 payload (+ start 2) gap)
  (replace payload page :start1 (+ start 4) :start2 offset :end2 (+ offset lower))
  (replace payload page :start1 (+ start 4 lower)
                        :start2 (+ offset lower gap) :end2 (+ offset +blcksz+))
  (+ start 4 (- +blcksz+ gap)))

(defun wal-encode-certified-page-gap (payload offset key reference xids lsn gap scratch &optional redo)
  "Stamp a compact image without changing the resident dirty page.
Eligible gaps that consist entirely of zeros can be checksummed in the encoded payload.
Compact redo also needs a checksum of the complete stamped page, so stamp
its private scratch copy before removing the gap."
  (destructuring-bind (relfilenode fork block) key
    (unless (and lsn (eq fork :main) (> gap 4))
      (error "invalid certified WAL page gap"))
    (unless (equal key (wal-dirty-reference-key reference))
      (error 'wal-dirty-store-error :cause "scratch page key mismatch"))
    (let* ((resident (wal-dirty-reference-page reference))
           (encoded-crc-table
             (when (and (null redo) (or (wal-large-encoded-gap-p gap)
                                        #+linux
                                        (wal-split-encoded-gap-p gap))
                        (typep resident '(simple-array (unsigned-byte 8) (*)))
                        (= (length resident) +blcksz+)
                        (typep payload '(simple-array (unsigned-byte 8) (*))))
               (wal-encoded-gap-crc-table)))
           (page (if encoded-crc-table resident scratch)))
      (unless encoded-crc-table
        (if resident
            (copy-private-page resident scratch)
            (wal-dirty-fill-spilled-page key reference scratch 0)))
      (let ((lower (page-lower page))
            (upper (page-upper page))
            (start (+ offset 12)))
        (unless (and (<= +size-of-page-header+ lower upper +blcksz+)
                     (= gap (- upper lower)))
          (error "certified WAL gap disagrees with page header"))
        (when (and encoded-crc-table (not (wal-page-gap-zero-p page lower upper)))
          ;; Keep the source bytes in the fallback checksum so the reader can
          ;; detect a certified gap that actually contains data.
          (copy-private-page page scratch)
          (setf page scratch encoded-crc-table nil))
        (unless encoded-crc-table
          (wal-stamp-page page lsn relfilenode block fork))
        (when redo
          (wal-set-u32 redo +wal-vacuum-result-crc-offset+ (wal-crc32 page)))
        (wal-copy-page-without-gap payload start page 0 lower gap)
        (when encoded-crc-table
          (let* ((page-start (+ start 4))
                 (page-end (+ page-start (- +blcksz+ gap))))
            (page-set-u64 payload (+ page-start +pd-lsn-off+) lsn)
            (page-set-u16 payload (+ page-start +pd-checksum-off+)
                          (wal-encoded-gap-checksum payload page-start page-end lower gap
                                                    relfilenode block encoded-crc-table))))
        (wal-put-page-image-fields payload offset relfilenode fork block xids :infer
                                   (+ 4 (- +blcksz+ gap)) +wal-page-image-gap-flag+)))))

(defun wal-copy-dirty-page-into (key reference payload start)
  "Fill a full page span from the version held by the publication."
  (cond ((and (wal-dirty-reference-p reference) (null (wal-dirty-reference-page reference)))
         (unless (equal key (wal-dirty-reference-key reference))
           (error 'wal-dirty-store-error :cause "scratch page key mismatch"))
         (wal-dirty-fill-spilled-page key reference payload start))
        (t (replace payload (wal-dirty-read-reference key reference) :start1 start))))

(defun wal-encode-primary-page-images (keys image-bytes lsn prefix-length &optional buffer gap-scratch vacuum-edits)
  "Encode primary pages into their final payload spans, reusing an exact-size BUFFER.
IMAGE-BYTES accounts for certified gaps when GAP-SCRATCH is supplied.
VACUUM-EDITS parallels KEYS for compact WAL. Fill each result checksum
while the private stamped page is still available."
  (let* ((size (+ prefix-length 4 image-bytes))
         (payload (if (and buffer (= (length buffer) size))
                      buffer
                      (make-array size :element-type '(unsigned-byte 8))))
         (offset (+ prefix-length 4)))
    (fill payload 0 :end prefix-length)
    (wal-set-u32 payload prefix-length (length keys))
    (dolist (key keys)
      (destructuring-bind (relfilenode fork block) key
        (let* ((reference (gethash key *wal-page-cache*))
               (xids (gethash key *wal-page-cache-xids*))
               (start (+ offset 12))
               (redo (when vacuum-edits (wal-vacuum-edit-redo (pop vacuum-edits))))
               (gap (if gap-scratch (wal-certified-page-gap reference) 0)))
          (unless reference (error "planned WAL page disappeared"))
          (if (> gap 4)
              (setf offset (wal-encode-certified-page-gap payload offset key reference xids lsn gap gap-scratch redo))
              (progn
                (wal-copy-dirty-page-into key reference payload start)
                (when lsn
                  (wal-stamp-page payload lsn relfilenode block fork start (+ start +blcksz+)))
                (when redo
                  (wal-set-u32 redo +wal-vacuum-result-crc-offset+ (wal-crc32 payload start (+ start +blcksz+))))
                (setf offset
                      (wal-put-page-image-fields payload offset relfilenode fork block xids :infer)))))))
    (unless (= offset (length payload))
      (error "WAL page-image size changed after planning"))
    payload))

(defun wal-encode-lz4-primary-page-record (raw prefix &optional work-buffer borrow-result-p)
  "Pack a raw page record before assigning its final LSN and page checksums.
A borrowed result shares the work buffer. The fifth value marks its payload end."
  (let* ((cursor (+ prefix 4))
         (output cursor)
         (encoded (if (and work-buffer (>= (length work-buffer) (length raw)))
                      work-buffer
                      (make-array (length raw) :element-type '(unsigned-byte 8))))
         (pages nil))
    (replace encoded raw :end2 cursor)
    (loop repeat (wal-u32 raw prefix)
          for source = (+ cursor 12)
          for target = (+ output 12)
          for source-end = (+ source +blcksz+)
          for next = (+ source-end 4 (* 8 (logand (wal-u32 raw source-end) #x3fffffff)))
          for fork-tag = (wal-u32 raw (+ cursor 4))
          for compressed = (wal-compress-lz4-page-tail raw source encoded
                                                       (+ target 2 +wal-lz4-page-prefix-size+))
          for target-end = (+ target (if (plusp compressed)
                                         (+ 2 +wal-lz4-page-prefix-size+ compressed)
                                         +blcksz+))
          do (replace encoded raw :start1 output :end1 target :start2 cursor :end2 source)
             (when (plusp compressed)
               (wal-set-u32 encoded (+ output 4) (logior fork-tag +wal-page-image-lz4-flag+))
               (page-set-u16 encoded target compressed))
             (replace encoded raw :start1 target-end :start2 source-end :end2 next)
             (push (list source target compressed (wal-u32 raw cursor)
                         (wal-page-fork-from-id fork-tag) (wal-u32 raw (+ cursor 8)))
                   pages)
             (setf cursor next
                   output (+ target-end (- next source-end))))
    (unless (= cursor (length raw))
      (error "invalid source size for compressed WAL page record"))
    (let* ((length (+ +wal-header-size+ (- output prefix)))
           (start (wal-next-record-start length))
           (lsn (+ start length)))
      (dolist (entry pages)
        (destructuring-bind (source target compressed node fork block) entry
          (wal-stamp-page raw lsn node block fork source (+ source +blcksz+))
          (if (plusp compressed)
              (replace encoded raw :start1 (+ target 2)
                                   :start2 source :end2 (+ source +wal-lz4-page-prefix-size+))
              (replace encoded raw :start1 target :start2 source :end2 (+ source +blcksz+)))))
      (values (if borrow-result-p encoded (subseq encoded 0 output))
              start lsn encoded output))))

(defconstant +wal-primary-page-receipt-size+ 20)
(defconstant +wal-max-primary-page-receipts+ 8)

(defstruct wal-primary-receipt-source
  (incarnation nil :read-only t)
  (timeline nil :read-only t)
  (namespace nil :read-only t))

(defun wal-maintenance-receipt-source (keys)
  "Use local WAL for bounded batches that would spill their page images."
  (declare (special *logical-capture-memory-bytes*))
  ;; Normal maintenance batches smaller than half a record use the spool
  ;; without a second sizing walk.
  (when (nthcdr 256 keys)
    (let ((records 0)
          (bytes 0))
      (map-wal-primary-page-key-chunks
       keys (lambda (chunk image-bytes)
              (declare (ignore chunk))
              (incf records)
              (incf bytes (+ +wal-primary-page-spool-prefix-size+ 4 image-bytes))))
      (when (and (<= records +wal-max-primary-page-receipts+)
                 (> bytes *logical-capture-memory-bytes*))
        (make-wal-primary-receipt-source :incarnation *wal-storage-incarnation*
                                         :timeline *wal-insert-timeline*
                                         :namespace *wal-segment-namespace*)))))

(defun wal-encode-primary-page-receipt (start end crc)
  (let ((receipt (make-array +wal-primary-page-receipt-size+
                             :element-type '(unsigned-byte 8))))
    (wal-set-u64 receipt 0 start)
    (wal-set-u64 receipt 8 end)
    (wal-set-u32 receipt 16 crc)
    receipt))

(defun wal-map-stamped-primary-page-spans (event prefix function)
  "Visit the raw stamped page spans in a freshly encoded primary event."
  (loop with offset = (+ prefix 4)
        repeat (wal-u32 event prefix)
        for start = (+ offset 12)
        for end = (+ start +blcksz+)
        do (funcall function start end)
           (setf offset (+ end 4 (* 8 (logand (wal-u32 event end) #x3fffffff)))))
  (values))

(defvar *wal-maintenance-page-event-pool* nil
  "Retired page record vectors available to the owning pressure-limited vacuum scan.")

(defun wal-take-recycled-page-event (pool length)
  "Remove an exact-size vector before handing it to the encoder."
  (let ((event (find length (cdr pool) :key #'length)))
    (when event
      (setf (cdr pool) (delete event (cdr pool) :test #'eq :count 1))
      (decf (car pool) length))
    event))

(defstruct wal-resident-page-preflight
  start end crc locations validated-p retained-p)

(defun wal-recycle-page-events (pool events &key preflights transaction-p)
  "Retain up to 8 MiB of transaction records or 4 MiB of maintenance records.
Smaller transaction records get more slots within the same byte budget.
Exclude buffers still held by a maintenance preflight."
  (let* ((budget (if transaction-p (* +wal-transaction-buffer-pages+ +blcksz+) (* 4 1024 1024)))
         (limit (if transaction-p
                    (ceiling budget (* +blcksz+ +wal-transaction-images-per-record+))
                    8)))
    (dolist (event events)
      (let ((length (length event)))
        (when (and (<= +blcksz+ length budget) (let ((proof (when preflights (gethash event preflights))))
                                                 (not (and proof (wal-resident-page-preflight-retained-p proof)))))
          (loop while (or (> (+ (car pool) length) budget)
                          (>= (length (cdr pool)) limit))
                do (decf (car pool) (length (car (last (cdr pool)))))
                   (setf (cdr pool) (nbutlast (cdr pool))))
          (incf (car pool) length)
          (push event (cdr pool)))))))

(defvar *wal-resident-page-preflights* nil
  "The synchronous maintenance spool and its bounded table of validated events.")

(defconstant +wal-max-resident-page-preflights+ 8)
(defconstant +wal-min-resident-page-preflight-bytes+ (* 8 +blcksz+)
  "Minimum resident payload where one bulk CRC offsets keeping the validated locations.")

(defun wal-note-resident-page-preflight (spool event start end crc)
  (when (eq spool (car *wal-resident-page-preflights*))
    (let ((entries (cdr *wal-resident-page-preflights*)))
      (cond ((logical-spool-stream spool) (clrhash entries))
            ((and (>= (- (length event) +wal-primary-page-spool-prefix-size+)
                      +wal-min-resident-page-preflight-bytes+)
                  (< (hash-table-count entries) +wal-max-resident-page-preflights+))
             (setf (gethash event entries)
                   (make-wal-resident-page-preflight :start start :end end :crc (or crc (wal-crc32 event)))))))))

(defun wal-check-resident-page-preflight (event proof lsn)
  "Verify the appended record or the full image staged for compact redo.
The latter has no full-image record header. Its checksum covers the entire
private spool event, including its version and stamped record end."
  (let* ((start (wal-resident-page-preflight-start proof))
         (prefix +wal-primary-page-spool-prefix-size+)
         (length (+ +wal-header-size+ (- (length event) prefix)))
         (crc (if start
                  (wal-u32 (wal-encode-record-header +wal-record-pages+ 0 start length event prefix) 28)
                  (wal-crc32 event))))
    (unless (and (= lsn (wal-resident-page-preflight-end proof))
                 (= crc (wal-resident-page-preflight-crc proof)))
      (error "validated primary WAL page record changed before apply"))))

(declaim (ftype function wal-plan-claim-record wal-append-claim-record wal-note-claim-anchor))

(defun wal-stage-primary-page-event (spool event start end crc transaction-p compress-p)
  "Keep local validation and apply independent of the wire encoding.
Transactions validate the staged pages before commit and again on apply.
A maintenance preflight can also cache a checksum of the private event
when a separate WAL encoding has no matching raw record CRC."
  (wal-set-u32 event 0 +wal-version+)
  (wal-set-u64 event 4 end)
  (logical-spool-append spool event
                        :resident-prefix-bytes (and transaction-p *wal-transaction-spool-memory-bytes*))
  (unless compress-p
    (wal-note-resident-page-preflight spool event start end crc)))

(defun wal-primary-append-pages (keys spool &key transaction-p receipt-source compress-p receipt-observer
                                              claim-write reuse-pool allow-certified-gaps-p)
  "Append and stage bounded WAL page records in sorted key order."
  (let* ((buffers (and transaction-p (wal-transaction-buffers-under-lock)))
         (reuse-pool (if buffers (wal-transaction-buffers-events buffers) reuse-pool))
         (buffer nil)
         (compression-buffer nil)
         (gap-scratch nil)
         (scan-gaps-p (and allow-certified-gaps-p *wal-certified-page-gaps-p*
                           (not compress-p) (not receipt-observer)))
         (prefix +wal-primary-page-spool-prefix-size+))
    (map-wal-primary-page-key-chunks
     keys
     (lambda (chunk image-bytes)
       (unless (and claim-write (wal-append-claim-record claim-write chunk spool))
         (let* ((gap-savings (if scan-gaps-p (wal-page-gap-savings chunk) 0))
                (gap-p (plusp gap-savings))
                (image-bytes (- image-bytes gap-savings)))
           (multiple-value-bind (event start lsn event-end)
               (if compress-p
                   (progn
                     (setf buffer (wal-encode-primary-page-images chunk image-bytes nil prefix buffer))
                     (multiple-value-bind (packed start lsn work-buffer packed-end)
                         (wal-encode-lz4-primary-page-record buffer prefix compression-buffer receipt-source)
                       (setf compression-buffer work-buffer)
                       (values packed start lsn packed-end)))
                   (let* ((length (+ +wal-header-size+ 4 image-bytes))
                          (start (wal-next-record-start length))
                          (lsn (+ start length)))
                     (values (wal-encode-primary-page-images
                              chunk image-bytes lsn prefix
                              (if (and reuse-pool (not (logical-spool-stream spool)))
                                  (wal-take-recycled-page-event reuse-pool (+ prefix 4 image-bytes))
                                  buffer)
                              (when gap-p (or gap-scratch (setf gap-scratch (make-page)))))
                             start lsn)))
             (multiple-value-bind (end crc)
                 (wal-append-record +wal-record-pages+ 0 event prefix (or event-end (length event)) t)
               (unless (= lsn end)
                 (error "WAL page-image LSN changed while appending"))
               (when claim-write
                 (wal-note-claim-anchor claim-write chunk start end event))
               (when receipt-observer
                 (funcall receipt-observer chunk start end
                          (unless compress-p
                            (let ((fingerprints nil))
                              (wal-map-stamped-primary-page-spans
                               event prefix
                               (lambda (start end) (push (wal-crc32 event start end) fingerprints)))
                              (nreverse fingerprints)))))
               (cond
                 (receipt-source
                  (logical-spool-append spool (wal-encode-primary-page-receipt start end crc)))
                 (t
                  (wal-stage-primary-page-event spool event start end crc transaction-p compress-p))))
             (when (and (not compress-p) (or receipt-source (logical-spool-stream spool)))
               (setf buffer event))))))
     transaction-p))
  (values))

(defun wal-primary-map-page-spool (spool visitor &optional defer-resident-p claim-pages)
  "Validate each staged record before VISITOR receives its page spans and bytes.
VISITOR must consume the record bytes before returning because storage can be reused.
During maintenance apply, SMGR can instead take ownership of an entire validated
resident event. Only these immutable events survive the end of the spool."
  (declare (ftype function wal-visit-claim-receipt))
  (let ((scratch nil)
        (preflights (and (eq spool (car *wal-resident-page-preflights*))
                         (not (logical-spool-stream spool))
                         (cdr *wal-resident-page-preflights*))))
    (call-with-wal-spool-owner
     spool
     (lambda ()
       (logical-spool-map-events
        spool
        (lambda (event)
          (unless (>= (length event) +wal-primary-page-spool-prefix-size+)
            (error "invalid primary WAL page spool record"))
          (let ((version (wal-u32 event 0))
                (lsn (wal-u64 event 4))
                (proof (when preflights (gethash event preflights))))
            (cond ((/= version +wal-version+)
                   (setf scratch (wal-visit-claim-receipt event claim-pages visitor scratch)))
                  ((and visitor proof (wal-resident-page-preflight-validated-p proof))
                   (wal-check-resident-page-preflight event proof lsn)
                   (let ((spans (wal-resident-page-preflight-locations proof)))
                     (if (and defer-resident-p (smgr-defer-resident-record event spans))
                         (setf (wal-resident-page-preflight-retained-p proof) t)
                         (funcall visitor spans event))))
                  (t
                   (let ((locations (wal-read-page-image-record
                                     event lsn +wal-primary-page-spool-prefix-size+
                                     (if (or visitor proof) :locations :validate))))
                     (cond (visitor (funcall visitor locations event))
                           (proof
                            (setf (wal-resident-page-preflight-locations proof) locations
                                  (wal-resident-page-preflight-validated-p proof) t))))))))
        :reuse-buffer-p t))))
  (values))

(defun wal-primary-map-page-receipts (spool source visitor)
  "Validate or apply receipts against the exact local WAL retained by the FIFO."
  (declare (notinline logical-spool-count))
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (unless (and (eq (wal-primary-receipt-source-incarnation source) *wal-storage-incarnation*)
               (eql (wal-primary-receipt-source-timeline source) *wal-insert-timeline*)
               (eq (wal-primary-receipt-source-namespace source) *wal-segment-namespace*)
               (<= 1 (logical-spool-count spool) +wal-max-primary-page-receipts+))
    (wal-invalid-input "invalid source for primary WAL page receipts"))
  ;; Before the terminal, the last output segment can still have buffered bytes.
  (unless visitor (finish-output *wal-output-stream*))
  (let ((buffer nil) (stream nil) (open-segment nil) (previous-end 0)
                     (limit (if visitor *wal-durable-lsn* *wal-end-lsn*)))
    (unwind-protect
         (call-with-wal-spool-owner
          spool
          (lambda ()
            (logical-spool-map-events
             spool
             (lambda (receipt)
               (unless (= (length receipt) +wal-primary-page-receipt-size+)
                 (wal-invalid-input "invalid primary WAL page receipt size"))
               (let* ((start (wal-u64 receipt 0))
                      (end (wal-u64 receipt 8))
                      (segment (floor start +wal-segment-size+)))
                 (unless (<= previous-end start end limit)
                   (wal-invalid-input "out-of-order primary WAL page receipt at ~d" start))
                 (unless (eql segment open-segment)
                   (when stream (close stream))
                   (setf stream nil
                         stream (open (wal-segment-path segment)
                                      :direction :input :element-type '(unsigned-byte 8))
                         open-segment segment))
                 (setf buffer
                       (wal-read-primary-page-receipt stream start end (wal-u32 receipt 16) buffer)
                       previous-end end)
                 (let ((locations (wal-read-page-image-record
                                   buffer end +wal-header-size+
                                   (if visitor :locations :validate))))
                   (when visitor (funcall visitor locations buffer))))))))
      (when stream (close stream))))
  (values))

(defun wal-primary-seal-page-spool (spool &optional receipt-source)
  "Preflight every staged record before publishing a terminal WAL record."
  (call-with-wal-spool-owner spool (lambda () (logical-spool-seal spool)))
  (if receipt-source
      (wal-primary-map-page-receipts spool receipt-source nil)
      (wal-primary-map-page-spool spool nil nil *wal-page-cache*))
  (values))

(defvar *wal-batch-page-writes-p* nil)
(defconstant +wal-page-write-run-limit+ +port-relation-write-vector-limit+)

(defun wal-restore-primary-page-span (page event span)
  (destructuring-bind (node block fork offset &optional lower gap compressed-end) span
    (declare (ignore node block fork))
    (cond (compressed-end (wal-restore-lz4-page-image page event offset compressed-end))
          (gap (wal-restore-heap-image-gap page event offset (+ offset (- +blcksz+ gap)) lower gap))
          (t (replace page event :start2 offset :end2 (+ offset +blcksz+))))))

(defun wal-full-page-span-p (span)
  "True when the validated span needs neither gap filling nor decompression."
  (not (or (sixth span) (seventh span))))

(defun wal-primary-page-span-run-length (spans &optional full-images-only-p)
  "Count the bounded sequential prefix of one record's validated locations.
A gap or compressed image needs restoration before writing."
  (destructuring-bind (node block fork &rest fields) (first spans)
    (declare (ignore fields))
    (loop for span in spans
          for (next-node next-block next-fork) = span
          for index below +wal-page-write-run-limit+
          while (and (= node next-node) (eq fork next-fork) (= next-block (+ block index))
                     (or (not full-images-only-p) (wal-full-page-span-p span)))
          count t)))

(defun wal-medium-gap-run-p (spans count)
  "Use matching endpoint gaps to select full runs likely to reuse ranges.
Each slot's actual range still determines whether it can skip zeroing."
  (when (= count +wal-page-write-run-limit+)
    (let* ((first (first spans))
           (last (nth (1- count) spans))
           (gap (sixth first)))
      (and gap (wal-medium-encoded-gap-p gap)
           (eql gap (sixth last))
           (eql (fifth first) (fifth last))))))

(defun wal-maintenance-run-gap-ranges (scratch spans count)
  "Use zero-range facts only within the scan that owns the write slab."
  (when scratch
    (let ((ranges (cdr scratch)))
      (cond ((and *smgr-deferred-write-owner* (wal-medium-gap-run-p spans count))
             (or ranges
                 (setf (cdr scratch)
                       (make-array +wal-page-write-run-limit+ :element-type '(unsigned-byte 32)
                                                              :initial-element 0))))
            (ranges (fill ranges 0) nil)))))

(declaim (inline wal-fill-primary-page-span-run))

(defun wal-fill-primary-page-span-run (slab page event spans count gap-ranges)
  "Fill the private write slab and track its known zero ranges when supplied.
Zero means unknown. Other entries pack the lower and upper byte offsets."
  (declare (type (or null (simple-array (unsigned-byte 32) (*))) gap-ranges))
  (loop for span in spans
        for (nil nil nil offset lower gap compressed-end) = span
        for index below count
        for destination = (* index +blcksz+)
        for previous = (when gap-ranges (aref gap-ranges index))
        do (when gap-ranges
             ;; Invalidate before any operation that could partially change the slot.
             (setf (aref gap-ranges index) 0))
           (cond ((and gap-ranges gap (wal-medium-encoded-gap-p gap))
                  (let* ((upper (+ lower gap))
                         (range (logior lower (ash upper (integer-length +blcksz+)))))
                    (wal-restore-heap-image-gap-at slab destination event offset
                                                   (+ offset (- +blcksz+ gap)) lower gap
                                                   (= previous range))
                    (setf (aref gap-ranges index) range)))
                 ((or gap compressed-end)
                  (replace slab (wal-restore-primary-page-span page event span) :start1 destination))
                 (t
                  (replace slab event :start1 destination :start2 offset
                                      :end2 (+ offset +blcksz+))))))

(defun wal-write-primary-page-span-run (slab page event spans count &optional gap-ranges)
  ;; The literal NIL lets the ordinary fill specialize away range tracking.
  (if gap-ranges
      (wal-fill-primary-page-span-run slab page event spans count gap-ranges)
      (wal-fill-primary-page-span-run slab page event spans count nil))
  (destructuring-bind (node block fork &rest fields) (first spans)
    (declare (ignore fields))
    (smgr-write-page-run node block fork slab count)))

(defvar *wal-deferred-page-spool* nil
  "The exact durable maintenance spool allowed to defer home writes during heap vacuum.")

(defvar *wal-deferred-heap-owner* nil
  "The storage reservation scoped to the current heap vacuum.")

(defun call-with-wal-deferred-heap-pages (relfilenode function)
  "Keep any durable deferred pages owned until this heap scan completes or unwinds."
  (let ((*wal-deferred-heap-owner* nil))
    (unwind-protect
         (progn
           (sb-sys:without-interrupts
             (sb-thread:with-mutex (*wal-lock*)
               (when (and *wal-ready* (not *wal-poisoned*))
                 (setf *wal-deferred-heap-owner*
                       (smgr-begin-deferred-pages relfilenode *wal-storage-incarnation*)))))
           (funcall function))
      (when (and *wal-deferred-heap-owner* (not *wal-poisoned*))
        (sb-sys:with-deadline (:seconds nil :override t)
          (sb-sys:without-interrupts
            (with-wal-publication-fence (begin-publication)
              (begin-publication)
              (smgr-finish-deferred-pages *wal-deferred-heap-owner*))))))))

(defun wal-admit-persisted-page-span (pages event span successor-pages file version)
  "Transfer an unborrowed resident WAL vector after its complete home write.
The WAL lock excludes new borrows of the dirty reference during transfer.
SUCCESSOR-PAGES is the next queued map, used only to avoid caching a page
already superseded by the next publication."
  (destructuring-bind (node block fork offset &optional lower gap compressed-end) span
    (declare (ignore lower))
    (when (and (eq fork :main) (not (or gap compressed-end))
               ;; Normal clean misses also require a recognized page layout.
               (= (page-u16 event (+ offset +pd-pagesize-version-off+))
                  (logior +blcksz+ +pg-page-layout-version+)))
      (let ((key (wal-page-key node block fork)))
        (declare (dynamic-extent key))
        (let* ((reference (gethash key pages))
               (page (when (wal-dirty-reference-p reference)
                       (wal-dirty-reference-page reference))))
          ;; Keep a superseded page eligible for recycling after retirement.
          ;; Check only the immediate successor to bound work per page.
          (when (and page
                     (not (and successor-pages (gethash key successor-pages)))
                     (wal-dirty-reference-recyclable-p reference)
                     (not (buf-page-borrowed-p page))
                     (smgr-admit-written-clean-page (wal-dirty-reference-key reference) page
                                                    event offset *wal-storage-incarnation* file version))
            ;; The dirty reference still accounts for the bytes until FIFO retirement.
            (setf (wal-dirty-reference-recyclable-p reference) nil)))))))

(defvar *wal-maintenance-page-write-scratch* nil
  "Optional scan-owned (SLAB . ZERO-RANGES) pair, allocated lazily.")

(defvar *wal-maintenance-batched-page-spool* nil
  "Exact maintenance spool allowed to use the scan's page-write slab.")

(defun wal-maintenance-run-writable-p (spans count event)
  "Return true if this run cannot contain a page eligible for a deferred heap write."
  (let ((owner *smgr-deferred-write-owner*))
    (or (null owner)
        (not (and (= (caar spans) (smgr-deferred-page-owner-node owner))
                  (eq (third (first spans)) :main)))
        ;; Gap images retain the complete page header. Keep compressed images
        ;; and existing pages that might qualify on the scalar deferral path.
        (loop for span in spans repeat count
              always (or (>= (second span) (smgr-deferred-page-owner-blocks owner))
                         (and (null (seventh span))
                              (not (smgr-deferred-prefix-header-p event (fourth span)))))))))

(defun wal-primary-apply-page-spool (spool &key split-p fault-on-first-write receipt-source cache-pages transaction-p successor-pages transaction-pages)
  "Apply validated page spans, preserving the batch's split fault point.
Transaction runs write full images directly from the validated record.
Single pages retain the caller's choice of buffered or positional writes.
Default maintenance runs amortize slab filling over at least four pages.
The explicit batching flag retains its existing short-run and deferral policy."
  (when cache-pages (assert (sb-thread:holding-mutex-p *wal-lock*)))
  (let* ((buffers (and transaction-p (sb-thread:holding-mutex-p *wal-lock*)
                       (wal-transaction-buffers-under-lock)))
         (pool (when buffers (wal-transaction-buffers-pages buffers)))
         (page nil)
         (maintenance-scratch (when (eq spool *wal-maintenance-batched-page-spool*)
                                *wal-maintenance-page-write-scratch*))
         (slab (car maintenance-scratch))
         (*smgr-deferred-write-owner*
           (when (and *wal-deferred-page-spool* (eq spool *wal-deferred-page-spool*)
                      (not split-p) *wal-deferred-heap-owner*
                      (eq *wal-storage-incarnation*
                          (smgr-deferred-page-owner-incarnation *wal-deferred-heap-owner*)))
             *wal-deferred-heap-owner*))
         (batch-p (or transaction-p *wal-batch-page-writes-p* maintenance-scratch))
         ;; Keep scalar writes through the selected split page, even across records.
         (awaiting-split-p (and split-p fault-on-first-write)))
    (labels ((scratch-page ()
               ;; Restoration overwrites every byte. Keep this vector private
               ;; until all scalar writes and any split fault hooks return.
               (or page (setf page (or (wal-take-recycled-dirty-page pool) (make-page)))))
             (write-run (pending count event)
               (if (> count 1)
                   (let* ((*port-positional-relation-io-p*
                            (or transaction-p *port-positional-relation-io-p*))
                          (offsets
                            (when (and *port-positional-relation-io-p*
                                       (typep event '(simple-array (unsigned-byte 8) (*))))
                              (loop for span in pending
                                    repeat count
                                    unless (wal-full-page-span-p span) do (return nil)
                                      collect (fourth span)))))
                     (if offsets
                         (destructuring-bind (node block fork &rest fields) (first pending)
                           (declare (ignore fields))
                           (smgr-write-page-run node block fork event count offsets))
                         (progn
                           (unless slab
                             (setf slab (make-array (* +wal-page-write-run-limit+ +blcksz+)
                                                    :element-type '(unsigned-byte 8)))
                             (when maintenance-scratch
                               (setf (car maintenance-scratch) slab
                                     (cdr maintenance-scratch) nil)))
                           (wal-write-primary-page-span-run
                            slab (scratch-page) event pending count
                            (wal-maintenance-run-gap-ranges maintenance-scratch pending count)))))
                   (destructuring-bind (relfilenode block fork &rest fields) (first pending)
                     (declare (ignore fields))
                     (multiple-value-prog1
                         (smgr-write relfilenode block
                                     (wal-restore-primary-page-span (scratch-page) event (first pending)) fork)
                       (when (and awaiting-split-p
                                  (or (null *wal-test-pause-relfilenode*)
                                      (and (eql *wal-test-pause-relfilenode* relfilenode)
                                           (plusp block))))
                         (setf awaiting-split-p nil)
                         (wal-test-pause :after-btree-split-page-write))))))
             (apply-record (spans event)
               (loop with pending = spans
                     while pending
                     do (let ((count (if (and batch-p (not awaiting-split-p))
                                         (let ((run (wal-primary-page-span-run-length pending transaction-p)))
                                           (if (or transaction-p *wal-batch-page-writes-p*
                                                   (and (>= run 4)
                                                        (wal-maintenance-run-writable-p pending run event)))
                                               (max 1 run)
                                               1))
                                         1)))
                          (multiple-value-bind (ignored file version) (write-run pending count event)
                            (declare (ignore ignored))
                            (when (and cache-pages file)
                              (loop for span in pending repeat count
                                    do (wal-admit-persisted-page-span cache-pages event span
                                                                      successor-pages file version))))
                          (setf pending (nthcdr count pending))))))
      (if receipt-source
          (wal-primary-map-page-receipts spool receipt-source #'apply-record)
          (wal-primary-map-page-spool spool #'apply-record
                                      (and *smgr-deferred-write-owner* (null cache-pages)) transaction-pages)))
    (when (and page pool)
      (let ((*wal-dirty-page-recycle-pool* pool))
        (wal-recycle-retired-dirty-page page t))))
  (values))

(defun wal-clear-page-cache (&optional excluded-relfilenodes)
  (wal-remove-dirty-pages *wal-page-cache* *wal-page-cache-xids* excluded-relfilenodes)
  (wal-dirty-close-empty-store)
  (values))

(defun wal-discard-relation-pages (relfilenodes)
  "Forget staged images for unpublished detached relations in RELFILENODES."
  (with-wal-page-state-lock
    (wal-discard-relation-pages-under-lock relfilenodes)
    (wal-dirty-close-empty-store))
  (values))

(defun postgres-current-timestamp ()
  "Microseconds since PostgreSQL's 2000-01-01 epoch, as GetCurrentTimestamp."
  (multiple-value-bind (seconds microseconds) (sb-ext:get-time-of-day)
    (+ (* (- seconds 946684800) 1000000) microseconds)))

;; TODO: Stream catalog serialization into a temporary file and write bounded
;; WAL chunks from it. Recovery already spills incomplete batches and borrows
;; the catalog bytes from the validated contiguous terminal payload.

(defun wal-segment-entry-names (&optional (directory (wal-directory)))
  "Return raw WAL entry names, including dangling links.

Follow a symlink at DIRECTORY itself. Enumeration errors are reported."
  (remove-if-not (lambda (name)
                   (and (> (length name) 4) (uiop:string-suffix-p name ".wal")))
                 (directory-entry-names directory :follow-symlinks t)))

(defun wal-discover-segments (&optional (timeline *wal-insert-timeline*)
                                (namespace *wal-segment-namespace*))
  "Select only the explicit timeline and grammar; never pick the newest branch."
  (sort (loop for name in (wal-segment-entry-names)
              append (multiple-value-bind (candidate segment)
                         (wal-parse-segment-name (subseq name 0 (- (length name) 4)) namespace)
                       (when (eql candidate timeline) (list segment))))
        #'<))

(defun wal-read-u64-payload (payload)
  (unless (= (length payload) 8)
    (error "WAL XID reset record has an invalid length"))
  (wal-u64 payload 0))

(declaim (inline prepare-wal-atomic-writer))

(defun prepare-wal-atomic-writer (path &optional mode)
  "Resolve staging names once. Each invocation still creates and syncs a fresh file."
  (when (equal (pathname-type path) "tmp")
    (error "WAL atomic write destination uses reserved temporary file type: ~a" path))
  (let ((temporary (make-pathname :type "tmp" :defaults path))
        (directory (make-pathname :name nil :type nil :defaults path)))
    (lambda (bytes) (atomic-replace-file path temporary directory bytes :mode mode))))

(defun wal-atomic-write-bytes (path bytes &key mode)
  "Durably replace PATH with BYTES. Reserve the tmp type for staging."
  (funcall (prepare-wal-atomic-writer path mode) bytes))

(defun wal-retired-segment-name-p (name)
  "Recognize an old primary WAL filename solely for startup refusal."
  (and (= 20 (length name))
       (string= name ".wal" :start1 16)
       (every (lambda (char) (find char "0123456789ABCDEF")) (subseq name 0 16))
       (<= (parse-integer name :end 16 :radix 16) 1099511627775)))

(defun wal-require-qualified-segment-names ()
  "Refuse legacy WAL names, including dangling directory entries."
  (when (some #'wal-retired-segment-name-p (wal-segment-entry-names))
    (error "startup requires timeline-qualified WAL. Initialize a fresh cluster.")))

(defun wal-check-serving-namespace-before-pid ()
  "Refuse legacy primary WAL under the startup flock before publishing PID state."
  (wal-require-qualified-segment-names)
  (wal-read-control-fields))

(defun wal-sync-segments (segments)
  (dolist (segment segments)
    (with-open-file (stream (wal-segment-path segment)
                            :direction :io
                            :element-type '(unsigned-byte 8)
                            :if-exists :append)
      (fsync-stream stream)))
  (values))

(declaim (ftype function wal-scan))

(defun wal-init ()
  "Initialize WAL under startup or equivalent quiescence.
Reject surviving page and CLOG debt and a nonempty cleanup domain before
replacement. Establish a fresh local identity; cleanup owners are released only
after cleanup is confirmed. Policy evidence is unavailable pending recovery when
the checkpoint or scanned WAL contains a policy witness."
  (require-primary-wal-writer-retired)
  (wal-require-no-pending-storage)
  (sb-thread:with-mutex (*wal-lock*)
    (when (and *wal-dirty-store*
               (zerop (wal-dirty-store-resident *wal-dirty-store*))
               (zerop (wal-dirty-store-disk-refs *wal-dirty-store*)))
      (wal-dirty-close-empty-store))
    (wal-require-no-temp-cleanup-under-lock))
  ;; Control identities must be accepted before even syncing directories: a child
  ;; control cannot cause legacy segment scanning, truncation, or tail adoption.
  (multiple-value-bind (checkpoint-lsn durable-lsn snapshot insertion checkpoint-timeline namespace metadata)
      (wal-read-control-fields)
    (when checkpoint-lsn (wal-require-supported-timelines insertion checkpoint-timeline))
    (wal-require-qualified-segment-names)
    (wal-replace-storage-incarnation)
    (setf *wal-control-metadata* metadata
          *wal-segment-namespace* (or namespace :timeline)
          *wal-insert-timeline* (or insertion 1)
          *wal-checkpoint-timeline* (or checkpoint-timeline 1)
          *wal-prev-timeline* (getf snapshot :prev-timeline (or insertion 1)))
    (wal-ensure-directory-durable *pgdata*)
    (wal-ensure-directory-durable (merge-pathnames "global/" *pgdata*))
    (wal-ensure-directory-durable (merge-pathnames "base/" *pgdata*))
    (wal-ensure-directory-durable (merge-pathnames "pg_wal/" *pgdata*))
    (wal-ensure-directory-durable (wal-replication-slot-directory) nil #o700)
    ;; Persist segment entries left visible before an earlier directory sync.
    (fsync-directory (wal-directory))
    (progn
      (when (and (null checkpoint-lsn) (wal-segment-entry-names))
        (error "WAL control file is missing while WAL segments exist"))
      (when *wal-dirty-store*
        (wal-clear-page-cache)
        (wal-dirty-close-empty-store)
        (when *wal-dirty-store* (error "dirty page references remain at WAL initialization")))
      (setf *wal-insert-timeline* (or insertion 1)
            *wal-checkpoint-timeline* (or checkpoint-timeline 1)
            *wal-xid-reserved-through* (getf snapshot :xid-reserved-through)
            *wal-checkpoint-snapshot* snapshot
            *wal-outcome-max-time* (if (plusp (or checkpoint-lsn 0))
                                       (getf snapshot :outcome-max-time)
                                       +wal-empty-outcome-time+)
            *wal-checkpoint-lsn* (or checkpoint-lsn 0)
            *wal-durable-lsn* (or durable-lsn 0)
            *wal-end-lsn* 0
            *wal-ready* t
            *wal-poisoned* nil
            *wal-page-cache-extents* nil
            *wal-page-cache* (make-hash-table :test #'equal)
            *wal-page-cache-xids* (make-hash-table :test #'equal)
            *wal-xid-first-lsn* (make-hash-table :test #'eql)
            *wal-snapshot-retention-pins* (make-hash-table :test #'eq)
            *wal-replication-slots* (make-hash-table :test #'equal)
            *wal-pending-deletes* '()
            *wal-pending-btree-split* nil
            *wal-output-stream* nil
            *wal-output-segment* nil
            *wal-explicit-write-frontier* nil
            *wal-async-flush-frontier* nil
            *wal-new-segments* '()
            *wal-test-pause-at* nil
            *wal-test-pause-relfilenode* nil
            *wal-test-pause-fired* nil)
      (unless checkpoint-lsn (wal-save-control-fields 0 0))
      (let ((fpw-marker-p nil) (logical-marker-p nil))
        (multiple-value-bind (end-lsn found-segments)
            (wal-scan (lambda (record)
                        (when (= (wal-record-type record) +wal-record-full-page-writes-change+)
                          (setf fpw-marker-p t))
                        (when (= (wal-record-type record) +wal-record-logical-decoding-status-change+)
                          (setf logical-marker-p t))))
          (setf *wal-end-lsn* end-lsn)
          (when (> end-lsn *wal-durable-lsn*)
            ;; Adopt only a complete, synced tail belonging to this insertion identity.
            (wal-sync-segments found-segments)
            (wal-save-durable-lsn end-lsn)))
        (with-wal-critical
          (wal-fpw-prepare-recovery snapshot fpw-marker-p)
          (wal-prepare-logical-policy-recovery snapshot logical-marker-p)))
      (setf *wal-test-pause-at*
            (let ((value (sb-ext:posix-getenv "PG_WAL_TEST_PAUSE_AT")))
              (and value (string-downcase value)))
            *wal-test-pause-relfilenode*
            (let ((value (sb-ext:posix-getenv "PG_WAL_TEST_PAUSE_RELATION")))
              (and value (parse-integer value :junk-allowed t)))))
    (values)))

(defun wal-test-pause (point &key sync-output)
  "Pause at POINT. SYNC-OUTPUT preserves pending WAL bytes without a flush claim."
  (when (and *wal-test-pause-at*
             (string= *wal-test-pause-at* (string-downcase (symbol-name point))))
    (when sync-output
      (wal-sync-output-bytes *wal-output-stream* *wal-new-segments*))
    (let ((marker (merge-pathnames
                   (format nil "test-paused-~a"
                           (string-downcase (symbol-name point)))
                   (wal-directory)))
          (resume (merge-pathnames
                   (format nil "test-resume-~a"
                           (string-downcase (symbol-name point)))
                   (wal-directory))))
      (with-open-file (stream marker :direction :output :if-exists :supersede
                                     :if-does-not-exist :create)
        (format stream "paused~%")
        (finish-output stream)
        (fsync-stream stream))
      (loop until (probe-file resume) do (sleep 0.1))
      (ignore-errors (delete-file resume))
      (ignore-errors (delete-file marker))))
  (values))

(defun wal-test-pause-once (point)
  "Pause once at POINT when the test environment selected that hook."
  ;; WAL-INIT selects the hook at startup. Only claiming it needs the mutex.
  (when (and *wal-test-pause-at*
             (string= *wal-test-pause-at* (string-downcase (symbol-name point)))
             (sb-thread:with-mutex (*wal-test-pause-lock*)
               (unless *wal-test-pause-fired*
                 (setf *wal-test-pause-fired* t))))
    (wal-test-pause point))
  (values))

(defun wal-relation-filennodes ()
  (let ((relfilenodes '()))
    (maphash (lambda (database-name database)
               (declare (ignore database-name))
               (maphash (lambda (table-name table)
                          (declare (ignore table-name))
                          (let ((relfilenode (pg-class-relfilenode table)))
                            (when relfilenode
                              (push relfilenode relfilenodes))))
                        (database-tables database))
               (maphash (lambda (index-name index)
                          (declare (ignore index-name))
                          (when (pg-index-relfilenode index)
                            (push (pg-index-relfilenode index) relfilenodes)))
                        (database-indexes database)))
             (catalog-databases (symbol-value '*catalog*)))
    relfilenodes))

(defun wal-remove-orphan-relations ()
  (let ((known (wal-relation-filennodes))
        (base (merge-pathnames "base/" *pgdata*))
        (removed nil))
    (dolist (path (directory (merge-pathnames "*" base)))
      (let ((relfilenode (ignore-errors
                          (and (member (pathname-type path) '(nil "vm")
                                       :test #'equal)
                               (parse-integer (pathname-name path))))))
        (when (and relfilenode (not (member relfilenode known :test #'eql)))
          (smgr-forget relfilenode :delete t)
          (setf removed t))))
    (when removed (fsync-directory base)))
  (values))

(declaim (ftype function startup-checkpoint-commit-ts-facts))

(declaim (ftype function wal-settle-page-publications-under-lock))

(defun wal-checkpoint-core ()
  "Write all cached pages, sync durable state, and advance the redo pointer.
Capture installed commit timestamp facts before taking storage locks. Under the
WAL lock, freeze resource facts before planning placement and rotation. Check the
encoded size against that plan before appending the checkpoint. Include known
full page writes policy, including OFF, and advance its checkpoint witness only
after checkpoint control publication. Include known logical status and advance
its witness at the same boundary. Extra full page images remain native format
when the policy is OFF.
Settle pending pages, then require page and CLOG debt to be empty before appending
any checkpoint batch records. Shutdown can defer recycling until its senders
release their claims to the retained WAL."
  (let ((commit-ts-facts (startup-checkpoint-commit-ts-facts)))
    ;; CHECKPOINT follows the global write-lock -> WAL-lock order.
    (with-write-lock
      (with-wal-critical
        (wal-settle-page-publications-under-lock)
        (wal-require-no-pending-storage)
        (wal-process-pending-logical-disable-under-lock #'values)
        (let ((keys (wal-primary-page-keys))
              (fpw-facts (wal-current-full-page-writes-fields))
              (logical-facts (wal-current-logical-decoding-fields)))
          (wal-primary-preflight-page-keys keys)
          (with-wal-primary-page-spool (spool)
            (wal-primary-record-page-xids keys (wal-append-batch-start))
            (wal-primary-append-pages keys spool)
            (wal-primary-seal-page-spool spool)
            (let* ((checkpoint-facts
                     (append (wal-copy-control-resource-fields *wal-control-metadata*)
                             commit-ts-facts (wal-outcome-time-fields *wal-outcome-max-time*)
                             fpw-facts logical-facts))
                   (size (wal-checkpoint-record-size checkpoint-facts))
                   (start (wal-next-record-start size))
                   (snapshot (wal-capture-checkpoint-snapshot start checkpoint-facts))
                   (payload (wal-encode-checkpoint-snapshot snapshot))
                   (checkpoint-end
                     (progn
                       (unless (= size (+ +wal-header-size+ (length payload)))
                         (error "checkpoint encoding differs from planned size"))
                       (wal-append-record +wal-record-checkpoint+ 0 payload))))
              (wal-flush)
              (wal-test-pause :after-checkpoint-wal-flush)
              (wal-primary-apply-page-spool spool)
              (wal-clear-page-cache)
              (smgr-fsync-all)
              (clog-fsync)
              (fsync-directory *pgdata*)
              (fsync-directory (merge-pathnames "base/" *pgdata*))
              (fsync-directory (merge-pathnames "global/" *pgdata*))
              (wal-save-checkpoint-control checkpoint-end snapshot (clog-file-extent))
              (wal-fpw-note-published-checkpoint snapshot)
              (wal-logical-note-published-checkpoint snapshot)
              (wal-test-pause :after-checkpoint-control)
              (wal-remove-checkpointed-segments-under-wal-lock checkpoint-end)))))))
  (values))

(declaim (ftype function wal-prepare-slot-recycling-under-lock))

(defun wal-checkpoint-recycling-segment (checkpoint-lsn)
  "Return the segment containing the checkpoint's last byte; zero for LSN zero."
  (if (zerop checkpoint-lsn) 0 (floor (1- checkpoint-lsn) +wal-segment-size+)))

(declaim (ftype function startup-primary-wal-archive-enabled-p query-temp-lstat))

(declaim (ftype function query-temp-open-directory query-temp-fd-child-path))

(declaim (ftype function wal-archive-try-reconcile-ready-under-lock wal-archive-recycle-segment))

(defun wal-remove-checkpointed-segments-under-wal-lock (checkpoint-lsn &optional (current *wal-durable-lsn*))
  "Plan and remove a contiguous WAL prefix under WAL exclusion.
Active standard-policy owners defer removal in a process-local ticket; the caller
retries outside locks after stopping them. Independent XID and snapshot floors
also constrain removal. CURRENT freezes the endpoint across that retry, while
each calculation captures the current retention settings."
  ;; Publish ready markers before other recycling fences.
  (when (startup-primary-wal-archive-enabled-p)
    (wal-archive-try-reconcile-ready-under-lock))
  (when (logical-slot-continuation-gc-fenced-p *pgdata*)
    (return-from wal-remove-checkpointed-segments-under-wal-lock (values)))
  (when *wal-shutdown-defer-recycling*
    (return-from wal-remove-checkpointed-segments-under-wal-lock (values)))
  (wal-settle-page-publications-under-lock)
  (wal-require-no-pending-page-publication)
  (let ((checkpoint-segment (wal-checkpoint-recycling-segment checkpoint-lsn)))
    (multiple-value-bind (keep-segment requests)
        (wal-prepare-slot-recycling-under-lock checkpoint-segment current)
      (when requests
        (setf *wal-slot-recycling-pending*
              (wal-capture-slot-recycling-work checkpoint-lsn current requests))
        (return-from wal-remove-checkpointed-segments-under-wal-lock
          (values nil requests)))
      (logical-test-failpoint :before-slot-wal-removal keep-segment)
      (setf *wal-slot-recycling-pending* nil)
      (let ((removed nil)
            (archiving (startup-primary-wal-archive-enabled-p)))
        (dolist (segment (wal-discover-segments))
          (when (< segment keep-segment)
            (if archiving
                (unless (wal-archive-recycle-segment segment) (return))
                (progn
                  (when (and *wal-output-stream* (eql segment *wal-output-segment*))
                    (close *wal-output-stream*)
                    (setf *wal-output-stream* nil *wal-output-segment* nil))
                  (handler-case
                      (progn
                        (delete-file (wal-segment-path segment))
                        (setf removed t))
                    (file-error () (return)))))))
        (when removed (fsync-directory (wal-directory))))))
  (values))

(defun wal-log-clog-reset-under-lock ()
  "Append and flush the reset record with staged pages under WAL lock.
The caller keeps WAL locked through subsequent CLOG file replacement; this
function does not replace the file itself."
  (assert (sb-thread:holding-mutex-p *wal-lock*))
  (wal-require-no-pending-storage)
  (let* ((next-xid (symbol-value '*next-xid*))
         (keys (wal-primary-page-keys))
         (payload (make-array 8 :element-type '(unsigned-byte 8) :initial-element 0)))
    (wal-primary-preflight-page-keys keys)
    (with-wal-primary-page-spool (spool)
      (wal-primary-record-page-xids keys (wal-append-batch-start))
      (wal-primary-append-pages keys spool)
      (wal-primary-seal-page-spool spool)
      (wal-set-u64 payload 0 next-xid)
      (wal-append-record +wal-record-clog-reset+ next-xid payload)
      (wal-flush)
      (wal-primary-apply-page-spool spool)
      (wal-clear-page-cache)))
  (values))

(defun wal-log-clog-reset ()
  "Log a CLOG reset under WAL exclusion after checking pending debt."
  (when *wal-ready*
    (with-wal-critical
      (wal-settle-page-publications-under-lock)
      (wal-require-no-pending-storage)
      (wal-log-clog-reset-under-lock)))
  (values))
