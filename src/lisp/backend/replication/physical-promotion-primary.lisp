;;;; Committed child startup never restores the retired standby generation.
;;;; Startup must choose its authority before it opens ordinary recovery storage.
;;;; Parent control plus a pending request requires the exact saved generation.
;;;; Child control instead requires a matching child checkpoint and history; it
;;;; must not depend on the old generation or receive spool, which may be gone.
;;;;
;;;; Only the owning postmaster, before listeners or under closed admission, may
;;;; finish the transition. Cold completion initializes ordinary primary storage.
;;;; A private live path can adopt verified child control while retaining readers
;;;; and storage. Both retire recovery triggers and remove pending control last.
;;;; A failure after child control is saved requires restart, not parent rollback.

(in-package #:pg)

(defun call-with-physical-promotion-child-checkpoint-record (path snapshot function)
  ;; Read the checkpoint record at SNAPSHOT's segment offset.  Keep the stream
  ;; open through FUNCTION; reject a short file or read.
  (multiple-value-bind (stream size) (physical-promotion-open-file path)
    (unwind-protect
         (let ((bytes (make-array (wal-checkpoint-record-size snapshot)
                                  :element-type '(unsigned-byte 8)))
               (offset (mod (getf snapshot :start) +wal-segment-size+)))
           (unless (<= (+ offset (length bytes)) size)
             (error "child checkpoint is truncated"))
           (file-position stream offset)
           (unless (= (length bytes) (read-sequence bytes stream))
             (error "child checkpoint differs from durable control"))
           (funcall function bytes))
      (close stream))))

(defun %physical-promotion-check-child-checkpoint
    (insertion checkpoint-timeline read-control with-history with-record function)
  ;; Validate control, history and checkpoint record images supplied by the
  ;; readers, then call FUNCTION with the snapshot, parsed history and metadata.
  ;; Readers keep the supplied images valid through their callbacks.  The caller
  ;; must enforce ownership and input stability for that scope.
  ;; A valid lineage position does not prove that earlier WAL remains retained.
  (multiple-value-bind (checkpoint durable snapshot timeline checkpoint-id namespace metadata)
      (funcall read-control)
    (unless (and (typep insertion '(integer 2 4294967295))
                 (= insertion checkpoint-timeline timeline checkpoint-id)
                 (eq namespace :timeline) snapshot (wal-checkpoint-snapshot-valid-p snapshot)
                 (= checkpoint (getf snapshot :end)) (<= checkpoint durable)
                 (= insertion (getf snapshot :timeline)))
      (error "child WAL control does not name a complete child checkpoint"))
    (funcall
     with-history (timeline-history-path insertion *pgdata*)
     (lambda (history-bytes)
       (let* ((history (timeline-check-lineage
                        (timeline-parse-history insertion (bytes->string history-bytes))))
              (parent (second history)) (start (getf snapshot :start))
              (path (wal-segment-path (floor start +wal-segment-size+) insertion :timeline)))
         (unless (and parent
                      (= (getf snapshot :prev-timeline) (timeline-history-entry-timeline parent))
                      (= insertion (timeline-at-point start history)))
           (error "child checkpoint differs from its history"))
         (timeline-check-resource-origin snapshot history)
         (funcall
          with-record path snapshot
          (lambda (bytes)
            (unless (equal snapshot
                           (wal-checkpoint-record-snapshot (wal-decode-record bytes start)))
              (error "child checkpoint differs from durable control"))
            (funcall function snapshot history metadata))))))))

(defun physical-promotion-check-child-checkpoint (insertion checkpoint-timeline)
  "Verify child checkpoint control, its WAL record and history without writes.
Return the checkpoint snapshot, parsed history and metadata. This check must
precede WAL scanning or tail repair. It needs no old generation, receive spool
or backup manifest: child control is now the recovery authority. Callers must
separately validate any selected retained archive before using it as proof or
granting writer authority. This lets a caller validate the root under its lease.
Read the checkpoint's actual encoded size and check any resource origin against
that history before accepting the control copy."
  (%physical-promotion-check-child-checkpoint
   insertion checkpoint-timeline #'wal-read-control-fields
   (lambda (path function) (funcall function (physical-promotion-read-file path)))
   #'call-with-physical-promotion-child-checkpoint-record #'values))

(defun physical-promotion-check-child-control (insertion checkpoint-timeline)
  (multiple-value-bind (snapshot history metadata)
      (physical-promotion-check-child-checkpoint insertion checkpoint-timeline)
    (physical-promotion-check-primary-retained snapshot history metadata)
    (values snapshot history)))

(defun physical-promotion-check-retiring-control (snapshot history &optional system-id (metadata nil supplied-p))
  "Check any remaining pending request against the committed child.
An absent request is normal after cleanup. If it remains, require the same
system identity, parent, child and fork, with no larger replay visibility counter.
Do not open its selected generation or receive spool."
  (let ((path (physical-recovery-control-path)))
    (when (wal-namespace-file-stat path t)
      (let* ((control (physical-recovery-read-control *pgdata*))
             (catalog (unless system-id (load-catalog))))
        (unless (equal (getf control :retained-reference)
                       (getf (if supplied-p metadata (nth-value 6 (wal-read-control-fields))) :retained-reference))
          (error "committed child differs from pending retained reference"))
        (unless (and (eql 3 (getf control :phase))
                     (= (getf control :promotion-child) (getf snapshot :timeline))
                     (= (getf control :applied-timeline (getf control :timeline)) (getf snapshot :prev-timeline))
                     (= (getf control :applied) (timeline-history-entry-begin (first history)))
                     (<= (getf control :next-xid) (getf snapshot :next-xid))
                     (= (getf control :system-id) (or system-id (catalog-system-identifier catalog))))
          (error "committed child contradicts its pending recovery metadata"))))))

(declaim (ftype function physical-promotion-live-slots physical-promotion-slot-history physical-promotion-slot-checker))

(defun physical-promotion-adoption-slot-check (fields history)
  "Bind the live slot inventory to the checked primary archive.
The caller holds quiescence through registration and runtime adoption."
  (let* ((state *physical-recovery-state*)
         (fork (getf state :applied))
         (slots (physical-promotion-live-slots fork)))
    (when slots
      (multiple-value-bind (parent boundary projected) (physical-promotion-retained-parent-history history)
        (let ((local (physical-promotion-slot-history state)))
          (unless (and (= parent (physical-recovery-replay-timeline state))
                       (= fork boundary)
                       (equalp projected local)
                       (equal (getf state :retained-reference) (getf (seventh fields) :retained-reference)))
            (error "live slots differ from the committed child history or archive"))
          (physical-promotion-slot-checker slots state local t))))))

(defun physical-promotion-prepare-primary-ownership (phase)
  "Tie pending parity and archive registration to one child control tuple.
Adoption and retirement are separate handoffs. Each reopens the checkpoint,
checks the remaining pending control and validates the whole archive under
its held directory before acquiring primary protection."
  (let* ((fields (multiple-value-list (wal-read-control-fields)))
         (history (physical-promotion-checked-child-history fields)))
    (physical-promotion-check-retiring-control
     (third fields) history (ecase phase (:adoption (catalog-system-identifier)) (:retirement nil))
     (seventh fields))
    (when (eq phase :retirement)
      (unless (and *postmaster-data-lock* (postmaster-pid-owned-p)
                   (or (and (eq *live-operation-quiescence-owner-thread* sb-thread:*current-thread*)
                            (not *live-operation-drain-open*))
                       (and (zerop *n-backends*) (not *wal-ready*))))
        (error "committed cleanup requires owned cold startup or quiescence"))
      ;; Check before registering a primary owner or removing recovery provenance.
      (logical-slot-copy-check-promotion))
    (physical-promotion-register-checked-primary
     fields history :check-segment (when (eq phase :adoption)
                                     (physical-promotion-adoption-slot-check fields history)))))

(defun physical-promotion-retire-recovery ()
  "Remove recovery triggers after verifying committed child control.
Require the owning cold postmaster or closed admission under quiescence.
Check every name before deleting any, then unlink and sync the PGDATA directory
for each step. Register primary archive protection and save source cleanup before
unlinking recovery provenance. Retire both signal names present at cleanup,
rather than only names seen at startup as in C PostgreSQL. This prevents recovery
re-entry on a cold retry. Unlink names without following symlink targets.
Remove pending control last, then retire its owner after primary control readback
and a check that pending control is absent. Old generation and receive directories
are no longer required for primary startup."
  (let ((fields (physical-promotion-prepare-primary-ownership :retirement))
        (names '(("standby.signal" :after-retire-standby-signal)
                 ("recovery.signal" :after-retire-recovery-signal)
                 ("recovery.required" :after-retire-required)
                 ("physical-follow-managed.control" :after-retire-follow-managed)
                 ("physical-backup.manifest" :after-retire-manifest)
                 ("physical-follow.control" :after-retire-follow)
                 ("physical-restartpoint.control" :after-retire-pointer)
                 ("physical-recovery.control" :after-retire-pending))))
    (physical-promotion-test-point :after-primary-retained-registration)
    (let ((cleanup (physical-follow-promotion-cleanup-config)))
      (when cleanup
        (physical-follow-controller-save-config cleanup)
        (setf names (remove "physical-follow.control" names :key #'first :test #'equal))
        (physical-promotion-test-point :after-retire-follow-transfer)))
    (dolist (entry names)
      (if (member (first entry) '("standby.signal" "recovery.signal") :test #'equal)
          (physical-recovery-signal-retirement-stat (first entry))
          (wal-namespace-file-stat (merge-pathnames (first entry) *pgdata*) t)))
    (dolist (entry names)
      (let ((path (merge-pathnames (first entry) *pgdata*)))
        (if (member (first entry) '("standby.signal" "recovery.signal") :test #'equal)
            (physical-recovery-unlink-signal (first entry))
            (when (wal-namespace-file-stat path t) (sb-posix:unlink (namestring path))))
        (physical-promotion-test-point (second entry))
        (fsync-directory *pgdata*)))
    (physical-promotion-retire-pending-retained fields)
    (physical-promotion-test-point :after-pending-retained-retirement))
  (values))

(defun physical-promotion-startup-primary-p ()
  "Recognize committed child control and finish interrupted trigger cleanup.
A phase-3 request whose insertion timeline still equals its parent remains pending,
even when that parent is itself a child. Invalid committed control is an error."
  (multiple-value-bind (checkpoint durable snapshot insertion checkpoint-timeline) (wal-read-control-fields)
    (declare (ignore checkpoint durable snapshot))
    (when (and insertion (> insertion 1))
      (let ((control (physical-recovery-read-control *pgdata* :missing-ok t)))
        (when (and (eql (getf control :phase) 3) (= insertion (getf control :timeline)))
          (return-from physical-promotion-startup-primary-p nil)))
      (wal-require-supported-timelines insertion checkpoint-timeline)
      (physical-promotion-retire-recovery)
      t)))

(defun physical-promotion-startup-pending-p ()
  "Complete a phase-3 request in the owning cold postmaster before listeners.
Hold command and reload locks, then close admission for reconstruction, child
commit and primary initialization. Return true only after all three succeed.
Return NIL when there is no pending request; propagate any validation failure."
  (when (eql 3 (getf (physical-recovery-read-control *pgdata* :missing-ok t) :phase))
    (sb-thread:with-mutex (*physical-follow-command-lock*)
      (sb-thread:with-mutex (*reload-run-lock*)
        (with-live-operation-quiescence
          (physical-promotion-resume-pending
           :artifact-checker #'physical-promotion-checkpoint-artifacts
           :publisher #'physical-promotion-complete-child))))
    t))

(declaim (ftype function wal-note-primary-ready))

(defun physical-promotion-live-xid-floor-valid-p (actual floor batch-end local-floor)
  "Check that FLOOR covers allocation state without skipping a wraparound gate.

ACTUAL is the replay visibility counter; BATCH-END and LOCAL-FLOOR bound local
allocation. All four values must be canonical counters or the exhaustion sentinel."
  (and (every (lambda (value)
                (and (typep value '(integer 3 18446744073709551616))
                     (= value (canonical-next-full-xid value))))
              (list actual floor batch-end local-floor))
       (<= (max actual batch-end local-floor) floor)
       (or (= (floor actual +xid-cycle+) (floor floor +xid-cycle+))
           (= floor (min +max-xid-one-past+ (xid-next-epoch-boundary actual))))))

(defun physical-promotion-read-physical-slots (&key reconcile-live parent logical-rows)
  "Read physical slots and require exact coverage of any supplied logical rows.
PARENT carries the original named PGDATA directory and its held root FD.
Reconciliation preserves the matching live physical slot objects."
  (unless (or (null parent)
              (and (consp parent) (pathnamep (car parent))
                   (uiop:absolute-pathname-p (car parent))
                   (uiop:directory-pathname-p (car parent))
                   (typep (cdr parent) 'fixnum) (not (minusp (cdr parent)))))
    (error "promotion slot parent requires a named directory and held descriptor"))
  (let ((expected (when logical-rows (make-hash-table :test #'equal))))
    (dolist (row logical-rows)
      (setf (gethash (first row) expected) (string->bytes (second row))))
    (let ((slots
            (slot-state-map
             (if parent (merge-pathnames "pg_replslot/" (car parent))
                 (wal-replication-slot-directory))
             (lambda (bytes name)
               (let ((logical (and expected (gethash name expected))))
                 (if logical
                     (progn
                       (unless (equalp logical bytes)
                         (error "durable logical slot ~a differs from pending promotion evidence" name))
                       (when reconcile-live
                         (let ((live (gethash name *wal-replication-slots*)))
                           (unless (and live (wal-logical-slot-p live)
                                        (equalp bytes (wal-encode-replication-slot
                                                       (wal-require-usable-replication-slot live))))
                             (error "live logical slot ~a differs from pending promotion evidence" name))))
                       (remhash name expected)
                       nil)
                     (let ((slot (physical-slot-decode bytes name)))
                       (when reconcile-live
                         (let ((live (gethash name *wal-replication-slots*)))
                           (unless (and (wal-replication-slot-p live) (wal-physical-slot-p live))
                             (error "promotion slot registry differs from its physical inventory"))
                           (wal-require-usable-replication-slot live)
                           (setf (wal-replication-slot-inactive-since slot)
                                 (wal-replication-slot-inactive-since live))
                           (unless (equalp (physical-slot-encode slot) (physical-slot-encode live))
                             (error "promotion slot durable state differs from its live generation"))
                           (setf slot live)))
                       slot))))
             :parent-fd (and parent (cdr parent)) :stabilize (null parent) :local-workspace t)))
      (when (and expected (plusp (hash-table-count expected)))
        (error "pending promotion evidence names missing logical slots"))
      (when (and reconcile-live (/= (length slots) (hash-table-count *wal-replication-slots*)))
        (error "promotion slot registry has unpersisted generations"))
      (nreverse (delete nil slots)))))

(defun physical-promotion-slot-history (state)
  (let ((parent (physical-recovery-replay-timeline state)))
    (timeline-check-lineage
     (timeline-parse-history
      parent (if (= parent 1) "" (bytes->string (timeline-history-bytes parent)))))))

(defun physical-promotion-slot-checker (slots state history committed)
  "Check every slot and return a streaming check for the retained root.
When there is no archive, the saved prefix must cover every reservation.
Committed child bytes must also match the fork segment when it is needed."
  (let* ((fork (getf state :applied))
         (fork-segment (floor fork +wal-segment-size+)))
    (multiple-value-bind (check restart) (physical-slot-range-checker slots (getf state :system-id) history fork)
      (when check
        (flet ((check-prefix (segment bytes)
                 (funcall check segment bytes)
                 (when (and committed (eql segment fork-segment))
                   (let ((child (physical-promotion-read-file
                                 (wal-segment-path segment (getf state :promotion-child) :timeline))))
                     (unless (and (<= (length bytes) (length child))
                                  (null (mismatch bytes child :end2 (length bytes))))
                       (error "public slot prefix differs from committed child WAL"))))))
          (if (getf state :retained-reference)
              #'check-prefix
              (let ((prefix (getf state :wal-prefix-bytes)))
                (when (< (floor restart +wal-segment-size+) fork-segment)
                  (error "physical slot predates the copied promotion prefix"))
                (unless (and (typep prefix '(vector (unsigned-byte 8)))
                             (= (length prefix) (mod fork +wal-segment-size+)))
                  (error "promotion lacks its exact saved fork prefix"))
                (check-prefix fork-segment prefix)
                (check-prefix nil nil)
                nil)))))))

(defun physical-promotion-check-slot-prefix (slots state &key committed)
  "Check all slot floors as part of one complete archive inspection."
  (let* ((history (physical-promotion-slot-history state))
         (check (physical-promotion-slot-checker slots state history committed))
         (reference (getf state :retained-reference)))
    (when reference
      (physical-promotion-check-retained-reference
       (getf state :system-id) reference (physical-recovery-replay-timeline state)
       history :end (getf state :applied) :check-segment check))
    t))

(defun physical-promotion-pending-slots (state parent)
  "Check logical evidence and read the non-temporary slots to protect."
  (let* ((evidence (when (getf state :logical-slot-evidence-digest)
                     (logical-slot-promotion-read-evidence state)))
         (slots (physical-promotion-read-physical-slots :parent parent
                                                        :logical-rows (getf evidence :slots))))
    (remove-if #'wal-replication-slot-temporary-p slots)))

(defun physical-promotion-check-pending-slots (state &optional parent)
  "Check slot floors and archive coverage for a standalone preflight."
  (physical-promotion-check-slot-prefix (physical-promotion-pending-slots state parent) state))

(defun physical-promotion-live-slots (fork &optional slot-parent logical-rows)
  "Check public slot generations and ordinary pins. Return the slots to check
against standby WAL or committed archive bytes under the same exclusion.
SLOT-PARENT, when supplied, is the caller-held named root and FD pair."
  (unless (and (zerop (hash-table-count *physical-source-pins*))
               (null (directory-entry-names (physical-source-pin-directory))))
    (error "live promotion requires an empty private source-pin inventory"))
  (let* ((state *physical-recovery-state*)
         (evidence (when (getf state :logical-slot-evidence-digest)
                     (logical-slot-promotion-read-evidence state)))
         (slots (physical-promotion-read-physical-slots :reconcile-live t :parent slot-parent
                                                        :logical-rows (or logical-rows (getf evidence :slots)))))
    (when slots
      (unless (and *physical-recovery-state*
                   (= fork (if (= 2 (getf *physical-recovery-state* :phase))
                               *last-replay-lsn*
                               (getf *physical-recovery-state* :applied))))
        (error "promotion physical slots require the exact applied fork")))
    (let ((first (* (floor fork +wal-segment-size+) +wal-segment-size+)))
      (maphash (lambda (owner lsn)
                 (declare (ignore owner))
                 (unless (and (typep lsn '(unsigned-byte 64)) (<= first lsn fork))
                   (error "retained WAL predates the planned child prefix")))
               *wal-snapshot-retention-pins*))
    slots))

(defun physical-promotion-check-live-retention (fork &optional slot-parent logical-rows)
  "Check live public slots and pins outside a primary ownership handoff."
  (let ((slots (physical-promotion-live-slots fork slot-parent logical-rows)))
    (when slots
      (if (= 2 (getf *physical-recovery-state* :phase))
          (physical-slot-check-standby-slots slots (catalog-system-identifier))
          (physical-promotion-check-slot-prefix slots *physical-recovery-state* :committed t)))))

(defun physical-promotion-check-clog-tail (actual next)
  "Reject settled status at and above ACTUAL without changing CLOG.

ACTUAL is replay's next FullXID; NEXT is the planned allocation floor. At an
unchanged wraparound gate, keep bits from the previous cycle until readers drain
and the cycle is frozen. An exhausted ACTUAL has no future IDs to check.
This check does not repair stale bits as C TrimCLOG does."
  (unless (or (= actual +max-xid-one-past+)
              (and (= actual next) (first-normal-xid-of-epoch-p actual)))
    (sb-thread:with-mutex (*clog-lock*)
      (file-position *clog-stream* (clog-byte-index actual))
      (let* ((head (read-byte *clog-stream* nil 0))
             (shift (clog-bit-shift actual))
             (bytes (make-array 8192 :element-type '(unsigned-byte 8))))
        (unless (zerop (ash head (- shift)))
          (error "live promotion found settled future CLOG status"))
        (loop for count = (read-sequence bytes *clog-stream*)
              while (plusp count)
              do (unless (loop for index below count always (zerop (aref bytes index)))
                   (error "live promotion found settled future CLOG status")))))))

(defun physical-promotion-check-allocation-floor (actual bound)
  "Check runtime state and return the canonical child allocation floor.

The floor covers actual next XID, complete source capacity and the local disk
floor.  Use this check before intent and again under the child namespace.
Slot retention is checked separately, with the appropriate archive owner."
  (let* ((local-floor (load-next-xid))
         (next (canonical-next-full-xid (max actual (1+ bound) local-floor))))
    (unless (physical-promotion-live-xid-floor-valid-p actual next *xid-batch-end* local-floor)
      (error "promotion allocation floor skips its wraparound gate"))
    (when *clog-stream* (physical-promotion-check-clog-tail actual next))
    next))

(defun physical-promotion-preflight-runtime (actual bound fork &optional slot-parent logical-rows)
  "Check the proposed allocation floor and live retention before intent."
  (prog1 (physical-promotion-check-allocation-floor actual bound)
    (cond (logical-rows (physical-promotion-check-live-retention fork slot-parent logical-rows))
          (slot-parent (physical-promotion-check-live-retention fork slot-parent))
          (t (physical-promotion-check-live-retention fork)))))

(defun physical-promotion-adopt-live-child-runtime ()
  "Adopt a verified committed child in the existing recovery runtime.

Require a clean, quiescent runtime and prove the checkpoint, history, pending
identity and saved catalog plan.  Persist the allocation floor under WAL then
XID lock before installing child scalars.  Keep catalog, CLOG, storage handles,
readers, retention state and the parent replay position.  Any failure fences
recovery; restart must classify durable control. Under the existing quiescence
requirements, reject pending page and CLOG debt and rotate the local WAL identity before
installing the child's state. Install FPW evidence from the committed child
checkpoint in the new WAL incarnation."
  (require-primary-wal-writer-retired)
  (let ((finished nil))
    (unwind-protect
         (progn
           (wal-require-no-pending-storage)
           (physical-promotion-check-context 3 :preserve-readers t)
           (unless (and *postmaster-data-lock* (postmaster-pid-owned-p)
                        *clog-stream* (open-stream-p *clog-stream*)
                        (input-stream-p *clog-stream*) (output-stream-p *clog-stream*)
                        (not (and *physical-restartpoint-worker*
                                  (sb-thread:thread-alive-p *physical-restartpoint-worker*)))
                        (not *wal-poisoned*) (not *wal-output-stream*)
                        (not *wal-output-segment*) (null *wal-new-segments*)
                        (zerop (hash-table-count *wal-page-cache*))
                        (null *wal-dirty-store*)
                        (zerop (hash-table-count *wal-page-cache-xids*))
                        (not *wal-page-batch*) (not *wal-page-batch-xids*)
                        (not *wal-page-batch-split*) (not *wal-pending-deletes*)
                        (zerop (hash-table-count *wal-xid-first-lsn*))
                        (not *wal-pending-btree-split*)
                        (not *xid-wrap-pending*) (not *xid-wrap-failure*)
                        (not *xid-wrap-completed-through*)
                        (not (load-xid-wrap-marker)))
             (error "live child adoption requires owned clean recovery runtime"))
           (destructuring-bind (checkpoint durable snapshot insertion checkpoint-timeline namespace metadata)
               (physical-promotion-prepare-primary-ownership :adoption)
             (let* ((next (getf snapshot :next-xid))
                    (proof (multiple-value-list
                            (physical-promotion-current-checkpoint-plan *physical-recovery-state*)))
                    (plan (first proof)))
               (unless (and (= checkpoint durable (getf snapshot :end) (getf plan :end))
                            (equal snapshot (getf plan :snapshot))
                            (equalp (catalog-image-bytes) (second proof))
                            (= *last-replay-lsn* (getf plan :fork))
                            (= *next-xid* (getf *physical-recovery-state* :next-xid)
                               (getf *physical-recovery-state* :observed-next-xid))
                            metadata (= (getf metadata :system-id) (catalog-system-identifier)
                                        (getf *physical-recovery-state* :system-id))
                            (= (getf metadata :db-state) +db-in-crash-recovery+)
                            (= insertion (getf *physical-recovery-state* :promotion-child))
                            (= (getf snapshot :next-oid) (catalog-next-oid *catalog*)))
                 (error "live child control differs from replayed identity or allocation floor"))
               (let ((*wal-segment-namespace* namespace)
                     (*wal-insert-timeline* insertion)
                     (*wal-checkpoint-timeline* checkpoint-timeline)
                     (*wal-checkpoint-snapshot* snapshot)
                     (*wal-checkpoint-lsn* checkpoint)
                     (*wal-durable-lsn* durable))
                 (unless (= next
                            (physical-promotion-check-allocation-floor
                             *next-xid* (getf (getf *physical-recovery-state* :source-reservation) :bound)))
                   (error "live child allocation proof differs from committed checkpoint")))
               (wal-ensure-directory-durable (wal-replication-slot-directory))
               (sb-thread:with-mutex (*wal-lock*)
                 (wal-replace-storage-incarnation-under-lock)
                 (sb-thread:with-mutex (*xid-lock*)
                   (unless (null *active-xids*) (error "live child has real active transactions"))
                   (sb-thread:with-mutex (*snapshot-count-lock*)
                     (maphash (lambda (old present)
                                (when (and present (> (snapshot-xmax old) next))
                                  (error "live child floor precedes a retained snapshot")))
                              *active-snapshot-set*))
                   (let ((*xid-batch-end* next)) (save-next-xid))
                   (physical-promotion-test-point :after-live-child-xid-floor)
                   (sb-sys:without-interrupts
                     (setf *next-xid* next *xid-batch-end* next
                           *xid-wrap-completed-through* nil
                           *wal-segment-namespace* namespace
                           *wal-insert-timeline* insertion
                           *wal-checkpoint-timeline* checkpoint-timeline
                           *wal-prev-timeline* (getf snapshot :prev-timeline)
                           *wal-outcome-max-time* (getf snapshot :outcome-max-time)
                           *wal-checkpoint-snapshot* (copy-list snapshot)
                           *wal-checkpoint-lsn* checkpoint *wal-durable-lsn* durable
                           *wal-end-lsn* durable *wal-xid-reserved-through* (1- next)
                           *wal-control-metadata* (copy-list metadata))))
                 (wal-fpw-install-recovered-state
                  (wal-fpw-state-from-checkpoint snapshot *wal-storage-incarnation*)
                  *wal-storage-incarnation*)
                 (wal-install-recovered-logical-policy
                  (wal-logical-status-from-checkpoint snapshot) *wal-storage-incarnation*))
               (physical-promotion-test-point :after-live-child-runtime)
               (setf finished t)
               checkpoint)))
      (unless finished (setf *physical-recovery-failed-p* t)))))

(defun physical-promotion-finish-child-primary (&optional publication)
  "Retire recovery triggers before clearing the recovery role and declaring readiness.
Report installed capacity on the new primary before declaring it ready, then
retire synchronous replication proof from the previous source. With PUBLICATION,
record the exact obsolete senders before the ready hook can fail; the outer
live promotion notifies them after releasing its fence. NIL notifies immediately."
  (physical-promotion-test-point :after-child-primary-initialization)
  (physical-promotion-retire-recovery)
  (sb-thread:with-mutex (*wal-lock*)
    (wal-refresh-logical-capture-slot-mirror-under-wal-lock))
  (setf *physical-recovery-state* nil *physical-recovery-failed-p* nil
        *physical-replay-seen-relfilenodes* nil)
  (wal-report-installed-resource-capacity)
  (wal-note-primary-ready)
  (if publication
      (multiple-value-bind (source obsolete)
          (sync-replication-new-source-incarnation :defer-notifications t)
        (declare (ignore source))
        (setf (physical-promotion-publication-obsolete publication) obsolete))
      (sync-replication-new-source-incarnation))
  (physical-promotion-test-point :after-child-primary-ready))

(defun physical-promotion-rebuild-live-logical-slots ()
  "Reconstruct copied-slot progress before opening the promoted child."
  (let* ((state *physical-recovery-state*)
         (metadata *wal-control-metadata*)
         (digest (getf metadata :logical-slot-evidence-digest)))
    (when digest
      (physical-promotion-check-lifecycle-context 3 :preserve-readers t)
      (let* ((timeline *wal-insert-timeline*)
             (history (timeline-read-history timeline))
             (end *wal-durable-lsn*)
             (system-id (catalog-system-identifier))
             (evidence (logical-slot-promotion-read-committed-evidence metadata timeline history))
             (rows (getf evidence :slots))
             (slots
               (sb-thread:with-mutex (*wal-lock*)
                 (physical-promotion-read-physical-slots :reconcile-live t :logical-rows rows)
                 (mapcar (lambda (row) (gethash (first row) *wal-replication-slots*)) rows))))
        (flet ((guard ()
                 (and (eq metadata *wal-control-metadata*)
                      (= timeline *wal-insert-timeline*)
                      (= end *wal-durable-lsn*)
                      (eq *live-operation-quiescence-owner-thread* sb-thread:*current-thread*)
                      (not *live-operation-drain-open*))))
          (let ((pending
                  (let ((*physical-recovery-state* nil))
                    (call-with-logical-wal-archive-core
                     system-id history :timeline #'guard #'catalog-system-identifier
                     (lambda (archive)
                       (mapcar
                        (lambda (slot)
                          (multiple-value-bind (owner role) (logical-slot-startup-start-position slot history)
                            (call-with-logical-wal-cursor
                             history :timeline (wal-replication-slot-restart-lsn slot) end owner role #'guard
                             (lambda (cursor)
                               (logical-slot-rebuild-pending-from-cursor
                                slot cursor end #'logical-wal-cursor-next))
                             :archive archive :batch-policy :logical-reader)))
                        slots))))))
            (sb-thread:with-mutex (*wal-lock*)
              (unless (and (eq state *physical-recovery-state*) (guard))
                (error "logical slot child changed during WAL reconstruction"))
              (physical-promotion-read-physical-slots :reconcile-live t :logical-rows rows)
              (mapc (lambda (slot progress)
                      (setf (wal-replication-slot-pending-xids slot) progress))
                    slots pending)))))))
  (values))

(defun physical-promotion-start-live-child-primary (&optional publication)
  "Privately adopt the child, close the receive spool and finish promotion.

Keep the existing CLOG stream, storage handles and reader state. The completion
caller must keep admission closed and fence any failure. PUBLICATION carries
sender retirement to the outer live promotion."
  (physical-promotion-adopt-live-child-runtime)
  (physical-promotion-rebuild-live-logical-slots)
  (when *physical-receive-store* (physical-store-close *physical-receive-store*))
  (setf *physical-receive-store* nil)
  (physical-promotion-finish-child-primary publication))

(defun physical-promotion-start-child-primary (&optional publication)
  "Initialize a committed child as an ordinary primary under closed admission.
Register the primary retained root before storage initialization loads slots.
Close standby storage, then hide recovery only in the initializer's dynamic
scope; the outer pending role still excludes writers. Retire recovery triggers
before declaring the primary ready. NIL PUBLICATION retains immediate sender
notification for cold startup. On failure restart from durable child control."
  (physical-promotion-restore-primary-retained)
  (when *physical-receive-store* (physical-store-close *physical-receive-store*))
  (setf *physical-receive-store* nil)
  (when *clog-stream* (close *clog-stream*) (setf *clog-stream* nil))
  (smgr-close-all)
  (let ((*physical-recovery-state* nil)) (initialize-primary-storage))
  (physical-promotion-finish-child-primary publication))

(defun physical-promotion-complete-child (&optional publication)
  "Commit child control, initialize the primary and return the checkpoint end.

Keep admission closed throughout.  The scoped reader-preservation flag selects
live adoption; otherwise initialize cold storage. An error or nonlocal exit
before child completion fences the process. A new process must classify durable
control before retrying.
PUBLICATION, when supplied, carries sender retirement through live completion."
  (let ((finished nil))
    (unwind-protect
         (let ((end (physical-promotion-publish-child-control)))
           (if *physical-promotion-preserve-readers-p*
               (physical-promotion-start-live-child-primary publication)
               (physical-promotion-start-child-primary publication))
           (setf finished t)
           end)
      (unless finished (setf *physical-recovery-failed-p* t)))))

(declaim (ftype function initialize-primary-storage))
