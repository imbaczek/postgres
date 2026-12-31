;;;; Shared physical WAL state, slot ownership, page references and frontiers.

(in-package #:pg)

(defconstant +wal-control-maximum-bytes+ 1024
  "Maximum control line characters, excluding its terminating newline.")

(declaim (ftype function logical-slot-continuation-gc-fenced-p))

(declaim (ftype function wal-running-xacts-record-info
                wal-append-running-xacts-under-lock))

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

(defstruct (wal-writer-position
            (:constructor make-wal-writer-position (incarnation timeline end)))
  "An LSN bound to the storage incarnation and insertion timeline that own it."
  (incarnation nil :read-only t) (timeline nil :read-only t) (end 0 :read-only t))

(defvar *wal-explicit-write-frontier* nil)

(defvar *wal-async-flush-frontier* nil)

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

(declaim (special *xid-lock* *active-xids*))
(declaim (ftype function wal-append-logical-changes
                wal-recovery-accept-logical-change-chunk
                wal-recovery-finish-logical-change-batch
                wal-recovery-reset-logical-change-batch
                clog-get clog-set clog-reset clog-fsync clog-file-extent))

(declaim (ftype function wal-checkpoint wal-drop-replication-slot
                wal-release-replication-slot-owner
                wal-invalidate-lagging-replication-slots-under-wal-lock
                wal-remove-checkpointed-segments))
(define-condition wal-input-validation-error (simple-error) ())

(defun wal-invalid-input (control &rest arguments)
  (error 'wal-input-validation-error
         :format-control control
         :format-arguments arguments))
