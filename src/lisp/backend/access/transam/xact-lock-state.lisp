;;;; xact-lock-state.lisp -- Transaction lock state and schema admission.

(in-package #:pg)

(defvar *xid-lock* (sb-thread:make-mutex :name "pg xid lock"))
(defvar *next-xid* +first-normal-xid+)
(defvar *active-xids* '())

;; All three structures are protected by *XID-LOCK*.  Capture mode is chosen
;; once per XID; arming a slot enables new XIDs before old uncaptured XIDs drain.
(defvar *logical-capture-xid-modes* (make-hash-table :test #'eql))

(defvar *logical-binary-required-xids* (make-hash-table :test #'eql)
  "Database OIDs of active XIDs requiring binary bytea; protected by *XID-LOCK*.")

(defvar *logical-capture-arming* (make-hash-table :test #'eq))

(defun logical-require-binary-bytea-for-xid (xid database-oid)
  (unless (and (integerp database-oid) (<= 1 database-oid #xffffffff))
    (error "invalid database OID for binary transport"))
  (sb-thread:with-mutex (*xid-lock*)
    (unless (member xid *active-xids* :test #'eql)
      (error "cannot mark an inactive transaction for binary transport"))
    (let ((prior (gethash xid *logical-binary-required-xids*)))
      (when (and prior (/= prior database-oid))
        (error "binary transport transaction database changed"))
      (setf (gethash xid *logical-binary-required-xids*) database-oid)))
  (values))

(defun wal-validate-logical-binary-capability-under-lock (xid)
  "Reject incompatible live slots before beginning XID's WAL publication."
  (multiple-value-bind (database-oid slot-creation-p)
      (sb-thread:with-mutex (*xid-lock*)
        (values (gethash xid *logical-binary-required-xids*)
                (plusp (hash-table-count *logical-capture-arming*))))
    (when database-oid
      (when slot-creation-p
        (wal-invalid-input "replication slot creation conflicts with binary-only bytea transaction"))
      (maphash
       (lambda (name slot)
         (declare (ignore name))
         (when (and (eq (wal-replication-slot-wal-status slot) :reserved)
                    (or (null (wal-replication-slot-database-oid slot))
                        (= database-oid (wal-replication-slot-database-oid slot)))
                    (not (eq (wal-slot-profile slot) :binary-bytea)))
           (wal-invalid-input "active replication slot cannot receive binary-only bytea")))
       *wal-replication-slots*)))
  (values))

(defvar *logical-capture-live-slots* nil
  "Live slot count, or NIL until authoritatively refreshed under WAL lock.")

(defvar *wal-level* :replica
  "Installed WAL level used to select each new XID's logical capture mode.")

(defvar *xid-wrap-lock* (sb-thread:make-mutex :name "pg xid wrap gate"))
(defvar *xid-wrap-work-lock* (sb-thread:make-mutex :name "pg xid wrap worker"))
(defvar *xid-wrap-cv* (sb-thread:make-waitqueue :name "pg xid wrap waitqueue"))
(defvar *xid-wrap-pending* nil)
(defvar *xid-wrap-failure* nil)
(defvar *xid-wrap-completed-through* nil)

;;; Relation access registrations let relation DDL wait for active transactions
;;; that have used a table, while preventing new accesses until it completes.
;;; Registrations live until the XID commits or aborts.
(defvar *relation-lock-mutex* (sb-thread:make-mutex :name "pg relation lock"))
(defvar *relation-lock-cv* (sb-thread:make-waitqueue :name "pg relation waitqueue"))
(defvar *relation-builders* (make-hash-table :test #'eql))
(defvar *relation-reader-blockers* (make-hash-table :test #'eql))
(defvar *relation-build-groups* (make-hash-table :test #'eq))
(defvar *relation-writers* (make-hash-table :test #'eql))
(defvar *relation-readers* (make-hash-table :test #'eql))

(defvar *recovery-reader-xids* (make-hash-table :test #'eql)
  "Process-local negative reader IDs, protected by *RELATION-LOCK-MUTEX*.
Membership lasts until transaction cleanup, including deferred backend cleanup.
These identities never enter the real active-XID set, CLOG or WAL.")

(defvar *relation-maintainers* (make-hash-table :test #'eql))

(defvar *relation-lock-object-limit* nil
  "Private object cap, or NIL before startup installs the relation limits.
Startup sizes this shared pool from the active max_locks_per_transaction setting;
a pending change leaves the installed pool in use until restart.")

(defvar *relation-lock-owner-limit* nil
  "Private relation-owner pair cap, or NIL for no limit; see object cap.")

(defvar *relation-resource-requests* (make-hash-table :test #'eq)
  "Pending gate tokens and copied relation sets, protected by the relation mutex.
These reserve capacity only; they do not grant conflict permissions.")

(defun print-relation-gate-token (object stream depth)
  (declare (ignore depth))
  (print-unreadable-object (object stream :type t :identity t)))

(defstruct (relation-gate-token
            (:constructor make-relation-gate-token (owner &optional kind))
            (:print-function print-relation-gate-token))
  "A gate scope with an owner independent of the build group metadata.
OWNER may be an XID or backend; a token without an owner identifies itself."
  (owner nil :read-only t)
  (kind nil :read-only t)
  ;; A timed-out waiter can ask this particular automatic sample to yield.
  cancel-requested-p)

(defvar *active-xid-backends* (make-hash-table :test #'eql)
  "Backend owners of active real XIDs, protected by *XID-LOCK*.")

(defvar *relation-wait-dependencies* (make-hash-table :test #'eq)
  "Gate tokens, XIDs, and snapshots blocking each backend under the relation lock.")

(defstruct referenced-key-wait
  identity
  xid
  exclusive-p)

(defvar *referenced-key-grants* (make-hash-table :test #'equalp)
  "Referenced index OID and canonical B-tree key to XID grants under the relation mutex.")

(defvar *referenced-keys-by-xid* (make-hash-table :test #'eql)
  "Reverse ownership for release after CLOG publication, under the relation mutex.")

(defun referenced-key-wait-owner-xid (dependency)
  "Resolve this edge only while the exact grant still conflicts."
  (let* ((xid (referenced-key-wait-xid dependency))
         (grant (assoc xid (gethash (referenced-key-wait-identity dependency) *referenced-key-grants*)
                       :test #'=)))
    (when (and grant (or (referenced-key-wait-exclusive-p dependency)
                         (eq (cdr grant) :exclusive)))
      xid)))

(defun relation-wait-owner (dependency)
  "Resolve a dependency only while the corresponding resource is still held."
  (etypecase dependency
    (integer
     (let ((owner (if (minusp dependency)
                      (gethash dependency *recovery-reader-xids*)
                      (sb-thread:with-mutex (*xid-lock*)
                        (gethash dependency *active-xid-backends*)))))
       (when (backend-p owner) owner)))
    (referenced-key-wait
     (let ((xid (referenced-key-wait-owner-xid dependency)))
       (when xid (relation-wait-owner xid))))
    (relation-gate-token
     (when (or (gethash dependency *relation-build-groups*)
               (loop for token being the hash-values of *relation-maintainers*
                       thereis (eq token dependency)))
       (let ((owner (relation-gate-token-owner dependency)))
         (etypecase owner
           (null nil)
           (backend owner)
           (integer (relation-wait-owner owner))))))
    (snapshot
     (sb-thread:with-mutex (*snapshot-count-lock*)
       (let ((owner (gethash dependency *active-snapshot-set*)))
         (when (backend-p owner) owner))))))

(defun relation-wait-cycle-p (backend)
  "Test whether BACKEND can reach itself through current wait dependencies."
  (let ((seen nil))
    (labels ((visit (actor)
               (and actor
                    (or (eq actor backend)
                        (when (gethash actor *relation-wait-dependencies*)
                          (unless seen (setf seen (make-hash-table :test #'eq)))
                          (unless (gethash actor seen)
                            (setf (gethash actor seen) t)
                            (follow actor))))))
             (follow (actor)
               (some (lambda (dependency) (visit (relation-wait-owner dependency)))
                     (gethash actor *relation-wait-dependencies*))))
      (follow backend))))

(defvar *relation-acquisition-deadlock-check-at* nil
  "A lock acquisition's deadline, or :UNARMED before its first sleep.")

(defun relation-deadlock-deadline (now)
  (+ now (ceiling (* (session-deadlock-timeout-ms *backend*)
                     internal-time-units-per-second)
                  1000)))

(defun relation-acquisition-deadlock-check-at (now)
  (when (eq *relation-acquisition-deadlock-check-at* :unarmed)
    (setf *relation-acquisition-deadlock-check-at* (relation-deadlock-deadline now)))
  *relation-acquisition-deadlock-check-at*)

(defvar *relation-lock-waiter-count* 0
  "Threads waiting for a relation change, including those without a backend.")

(defvar *recovery-reader-xid-counter* 0)

(defconstant +relation-reader-slot-width+ 4)

(defstruct relation-reader-slot
  (lock (sb-thread:make-mutex :name "pg local relation reader"))
  open-p
  backend
  (next 0)
  (end 0)
  (nodes (make-array +relation-reader-slot-width+ :initial-element nil)))

(defvar *relation-reader-slots*
  (coerce (loop repeat 16 collect (make-relation-reader-slot)) 'simple-vector)
  "Bound registration independently of backend churn, parking and deferred cleanup.
PID collisions fall back to the shared registry. Never take its mutex under a slot.")

(defvar *open-relation-reader-slots* nil
  "Slots to transfer before inspecting shared registrations, under the relation mutex.")

(defun transfer-relation-readers ()
  "Like FastPathTransferRelationLocks, exclude new grants before inspecting users.
The registry mutex excludes reopening. Each slot lock serializes publication
against local cleanup. Leave no gap between closing a slot and publishing its owner."
  (loop while *open-relation-reader-slots*
        for slot = (first *open-relation-reader-slots*)
        do (sb-thread:with-mutex ((relation-reader-slot-lock slot))
             (sb-sys:without-interrupts
               (setf (relation-reader-slot-open-p slot) nil)
               (let ((backend (relation-reader-slot-backend slot)))
                 (when backend
                   (let ((xid (backend-virtual-reader-xid backend)))
                     (setf (gethash xid *recovery-reader-xids*) backend)
                     (loop for node across (relation-reader-slot-nodes slot)
                           while node do (pushnew xid (gethash node *relation-readers*)))
                     (setf (backend-local-reader-slot backend) nil
                           (relation-reader-slot-backend slot) nil))))
               (pop *open-relation-reader-slots*)))))

(defmacro with-relation-registry ((&key brief) &body body)
  "Make every local reader visible to shared observers before checking gates,
quotas, dependencies or retirement. Waiters keep admission closed while asleep."
  `(sb-thread:with-mutex (,(if brief '(briefly-wait-for-mutex *relation-lock-mutex*) '*relation-lock-mutex*))
     (when *open-relation-reader-slots* (transfer-relation-readers))
     ,@body))

(defun open-relation-reader-slot (slot)
  "Only open in an empty shared registry. Reserve capacity conservatively for all slots,
including parked owners. ID blocks share the normal negative transaction sequence."
  (sb-thread:with-mutex (*relation-lock-mutex*)
    (when (and (zerop *relation-lock-waiter-count*)
               (zerop (hash-table-count *relation-resource-requests*))
               (zerop (hash-table-count *relation-builders*))
               (zerop (hash-table-count *relation-reader-blockers*))
               (zerop (hash-table-count *relation-maintainers*))
               (zerop (hash-table-count *relation-writers*))
               (zerop (hash-table-count *relation-readers*))
               (zerop (hash-table-count *recovery-reader-xids*))
               *relation-lock-object-limit* *relation-lock-owner-limit*
               (<= (* (length *relation-reader-slots*) (length (relation-reader-slot-nodes slot)))
                   (min *relation-lock-object-limit* *relation-lock-owner-limit*)))
      (sb-thread:with-mutex ((relation-reader-slot-lock slot))
        (sb-sys:without-interrupts
          (when (= (relation-reader-slot-next slot) (relation-reader-slot-end slot))
            (setf (relation-reader-slot-next slot) *recovery-reader-xid-counter*
                  (relation-reader-slot-end slot) (incf *recovery-reader-xid-counter* 4096)))
          (unless (relation-reader-slot-open-p slot)
            (push slot *open-relation-reader-slots*)
            (setf (relation-reader-slot-open-p slot) t))
          t)))))

(defun try-local-relation-reader (backend nodes)
  "Grant the first small set as a unit. Borrow no storage from the plan.
Recheck admission under the slot lock even after opening it ourselves."
  (let ((slot (svref *relation-reader-slots* (mod (backend-pid backend) (length *relation-reader-slots*)))))
    (when (and nodes (<= (length nodes) +relation-reader-slot-width+)
               (or (and (relation-reader-slot-open-p slot)
                        (< (relation-reader-slot-next slot) (relation-reader-slot-end slot)))
                   (open-relation-reader-slot slot)))
      (sb-thread:with-mutex ((relation-reader-slot-lock slot))
        (when (and (relation-reader-slot-open-p slot)
                   (not (relation-reader-slot-backend slot))
                   (< (relation-reader-slot-next slot) (relation-reader-slot-end slot)))
          (sb-sys:without-interrupts
            ;; CAR and CDR of NIL clear the tail after a shorter grant.
            (loop for i below +relation-reader-slot-width+ for rest = nodes then (cdr rest)
                  do (setf (svref (relation-reader-slot-nodes slot) i) (car rest)))
            (setf (relation-reader-slot-backend slot) backend
                  (backend-local-reader-slot backend) slot
                  (backend-virtual-reader-xid backend) (- (incf (relation-reader-slot-next slot))))))))))

(defun release-local-relation-reader (backend xid)
  "If transfer won the race, use shared retirement and its waiter notification."
  (let ((slot (backend-local-reader-slot backend)))
    (when slot
      (sb-thread:with-mutex ((relation-reader-slot-lock slot))
        ;; Retry an interrupted publication through the shared registry.
        (when (and (relation-reader-slot-open-p slot)
                   (eq backend (relation-reader-slot-backend slot))
                   (eql xid (backend-virtual-reader-xid backend)))
          (sb-sys:without-interrupts
            (setf (relation-reader-slot-backend slot) nil
                  (backend-local-reader-slot backend) nil
                  (backend-virtual-reader-xid backend) nil)
            t))))))

(defun wait-for-relation-change (&optional deadline)
  "Sleep with a waiter registered under the relation mutex."
  (sb-sys:without-interrupts
    (incf *relation-lock-waiter-count*)
    (unwind-protect
         (sb-sys:with-local-interrupts
           (if deadline
               (condition-wait-with-timeout *relation-lock-cv* *relation-lock-mutex* deadline)
               (condition-wait-with-timeout *relation-lock-cv* *relation-lock-mutex*)))
      ;; A timeout or nonlocal exit can unwind the wait without the mutex.
      (sb-thread:with-recursive-lock (*relation-lock-mutex*)
        (decf *relation-lock-waiter-count*)))))

(defun notify-relation-waiters ()
  "Call under the same mutex used to test the wait condition.
Waiters register before releasing that mutex, so an empty count permits
skipping the broadcast without missing a transition."
  (when (plusp *relation-lock-waiter-count*)
    (sb-thread:condition-broadcast *relation-lock-cv*)))

(defun try-wake-cancelled-relation-waiter (backend)
  "Try to wake a statement waiting for a relation or a transaction ID.
Call after releasing the admission and frame locks. Take only the raw
mutex so a cancel cannot transfer local reader slots. If another thread
holds it or registration has not finished, the bounded interrupt poll still
sees the pending flag. The shared queue wakes other waiters too."
  (sb-thread:with-recursive-lock (*relation-lock-mutex* :wait-p nil)
    (when (gethash backend *relation-wait-dependencies*)
      (notify-relation-waiters)))
  (values))

(defun wait-for-relation-dependencies (blockers)
  "Publish the current wait edges and sleep while BLOCKERS prevent admission."
  (check-for-interrupts)
  (if (null *backend*)
      (wait-for-relation-change)
      (sb-sys:without-interrupts
        (unwind-protect
             (progn
               (setf (gethash *backend* *relation-wait-dependencies*) blockers)
               (let* ((now (get-internal-real-time))
                      (check-at (relation-acquisition-deadlock-check-at now)))
                 (when (>= now check-at)
                   (when (relation-wait-cycle-p *backend*)
                     (ereport "40P01" "deadlock detected"))
                   ;; Like ProcSleep, ask ordinary automatic maintenance to
                   ;; yield after deadlock_timeout. Never interrupt a catalog
                   ;; publication, or cancel a later job on the same thread.
                   (dolist (blocker blockers)
                     (when (and (relation-gate-token-p blocker)
                                (eq :autoanalyze (relation-gate-token-kind blocker)))
                       (setf (relation-gate-token-cancel-requested-p blocker) t))))
                 (with-backend-wait-state (*backend* backend-activity-wait-event
                                                     (if (backend-waiting-xid *backend*)
                                                         :transactionid :relation))
                   (sb-sys:with-local-interrupts
                     (multiple-value-prog1
                         (wait-for-relation-change (and (< now check-at) check-at))
                       (check-for-interrupts))))))
          (sb-thread:with-recursive-lock (*relation-lock-mutex*)
            (remhash *backend* *relation-wait-dependencies*))))))

(defun relation-build-admission-blocker (relfilenode)
  "Return a gate that must retire before new DML blockers can be published."
  (or (gethash relfilenode *relation-builders*)
      (let ((maintenance (gethash relfilenode *relation-maintainers*)))
        ;; A gate owner may still register readers. Do not let a
        ;; waiting builder block that registration.
        (when (and maintenance (member (relation-gate-token-kind maintenance)
                                       '(:concurrent-index :analyze :autoanalyze)))
          maintenance))))

(defun relation-maintenance-admission-blocker (relfilenode)
  (or (gethash relfilenode *relation-builders*)
      (gethash relfilenode *relation-maintainers*)))

(defun relation-resource-footprint-under-lock (&optional requested owner)
  "Count distinct relations and relation-owner pairs under relation exclusion.
Count published reader, writer, builder and maintainer registrations together
with pending requests.
Modes and upgrades for the same pair count once. REQUESTED adds the whole
prospective set. Resolve each backend once per count, using its virtual or real
XID if present, otherwise the backend itself; do not force XID allocation.
Recounting after release needs no separate ledger."
  (unless (sb-thread:holding-mutex-p *relation-lock-mutex*)
    (error "relation resource accounting requires relation exclusion"))
  (let ((objects (make-hash-table :test #'eql))
        (backends (make-hash-table :test #'eq)))
    (labels ((identity-of (value)
               (cond
                 ((relation-gate-token-p value)
                  (let ((actor (relation-gate-token-owner value)))
                    (if actor (identity-of actor) value)))
                 ((backend-p value)
                  (or (gethash value backends)
                      (setf (gethash value backends)
                            (or (backend-virtual-reader-xid value)
                                (backend-xid value) value))))
                 (t value)))
             (note (node actor)
               (let ((owners (or (gethash node objects)
                                 (setf (gethash node objects)
                                       (make-hash-table :test #'eql)))))
                 (setf (gethash (identity-of actor) owners) t))))
      (dolist (registrations (list *relation-readers* *relation-writers*))
        (maphash (lambda (node owners)
                   (dolist (actor owners) (note node actor)))
                 registrations))
      (dolist (registrations (list *relation-builders* *relation-maintainers*))
        (maphash #'note registrations))
      (maphash (lambda (request nodes)
                 (dolist (node nodes) (note node request)))
               *relation-resource-requests*)
      (dolist (node requested) (note node owner))
      (values (hash-table-count objects)
              (loop for owners being the hash-values of objects
                    sum (hash-table-count owners))))))

(defun relation-resource-footprint ()
  "Return the current object and owner-pair counts under relation exclusion."
  (with-relation-registry ()
    (relation-resource-footprint-under-lock)))

(defun relation-resource-check-under-lock (requested owner)
  "Check the complete prospective set before publishing any registration.
Each registration contributes at most one object and one owner pair.
Only count distinct identities when overlaps could decide admission."
  (when (or *relation-lock-object-limit* *relation-lock-owner-limit*)
    (unless (sb-thread:holding-mutex-p *relation-lock-mutex*)
      (error "relation resource accounting requires relation exclusion"))
    (flet ((fits-p (objects owners)
             (and (or (null *relation-lock-object-limit*)
                      (<= objects *relation-lock-object-limit*))
                  (or (null *relation-lock-owner-limit*)
                      (<= owners *relation-lock-owner-limit*))))
           (entries (table)
             (loop for group being the hash-values of table sum (length group))))
      ;; Include every source visited by RELATION-RESOURCE-FOOTPRINT-UNDER-LOCK.
      (let ((bound (+ (length requested)
                      (hash-table-count *relation-builders*)
                      (hash-table-count *relation-maintainers*)
                      (entries *relation-readers*)
                      (entries *relation-writers*)
                      (entries *relation-resource-requests*))))
        (unless (or (fits-p bound bound)
                    (multiple-value-call #'fits-p
                      (relation-resource-footprint-under-lock requested owner)))
          (ereport "53200" "out of shared memory"
                   :hint "You might need to increase \"max_locks_per_transaction\".")))))
  (values))

(defun call-with-relation-resource-request (requested token function)
  "Reserve capacity for REQUESTED before calling FUNCTION outside the mutex.
TOKEN is fresh and carries the eventual owner's identity. Initial mutex entry is
interruptible; the check and insertion are masked. FUNCTION waits for conflicts
and, under the mutex with interrupts masked, removes the request and publishes
the actual registrations together. It owns cleanup of any granted gates. On
exit this wrapper removes any remaining request with interrupts masked, so
cancellation and the grant handoff both leave no pending reservation."
  (when (sb-thread:holding-mutex-p *relation-lock-mutex*)
    (error "relation requests must enter outside relation exclusion"))
  (let ((nodes (remove-duplicates (copy-list requested) :test #'=))
        (published nil))
    (unwind-protect
         (progn
           (with-relation-registry ()
             (sb-sys:without-interrupts
               (when (nth-value 1 (gethash token *relation-resource-requests*))
                 (error "relation request is already queued"))
               (relation-resource-check-under-lock nodes token)
               (setf published t)
               (setf (gethash token *relation-resource-requests*) nodes)))
           (funcall function token))
      (when published
        (sb-sys:without-interrupts
          (with-relation-registry ()
            (remhash token *relation-resource-requests*)))))))

;; Exported initial-copy snapshots pin a schema view across multiple relation
;; reads. PostgreSQL holds relation locks for DDL and AccessExclusiveLock for
;; VACUUM FULL. This global gate excludes exported snapshot scopes from schema
;; changers, while allowing independent DDL operations to overlap. Conflicting
;; DDL still uses the relation gates and catalog locks below. Ordinary VACUUM
;; stays outside because its pruning horizon honors the MVCC snapshot.
(defvar *schema-lock-mutex* (sb-thread:make-mutex :name "pg schema lock"))
(defvar *schema-lock-cv* (sb-thread:make-waitqueue :name "pg schema waitqueue"))
(defvar *schema-read-lock-count* 0)
(defvar *schema-write-lock-owners* nil)
(defvar *schema-write-lock-waiters* 0)
(defvar *schema-read-lock-held* nil)
(defvar *schema-write-lock-held* nil)

(defvar *exported-snapshot-backend* nil)
(defvar *exported-snapshot-cleanup* nil)

(defun acquire-schema-read-lock (on-acquired)
  "Acquire the schema read side and publish ownership before interrupts resume."
  (sb-thread:with-mutex (*schema-lock-mutex*)
    (loop while (or *schema-write-lock-owners*
                    (plusp *schema-write-lock-waiters*))
          do (check-for-interrupts)
             (condition-wait-with-timeout *schema-lock-cv*
                                          *schema-lock-mutex*))
    (sb-sys:without-interrupts
      (incf *schema-read-lock-count*)
      (funcall on-acquired)))
  (values))

(defun release-schema-read-lock ()
  (sb-sys:without-interrupts
    (sb-thread:with-mutex (*schema-lock-mutex*)
      (unless (plusp *schema-read-lock-count*)
        (error "schema read lock released without an owner"))
      (decf *schema-read-lock-count*)
      (when (zerop *schema-read-lock-count*)
        (sb-thread:condition-broadcast *schema-lock-cv*))))
  (values))

(defun acquire-schema-write-lock (on-acquired)
  "Join the schema changer cohort; ON-ACQUIRED publishes cleanup ownership.

The wait remains interruptible. Waiter accounting and the successful ownership
handoff are interrupt-free so cancellation cannot strand either state."
  (let ((token (gensym "SCHEMA-WRITER-"))
        (queued nil))
    (unwind-protect
         (progn
           (sb-thread:with-mutex (*schema-lock-mutex*)
             (sb-sys:without-interrupts
               (incf *schema-write-lock-waiters*)
               (setf queued t))
             (loop while (plusp *schema-read-lock-count*)
                   do (check-for-interrupts)
                      (condition-wait-with-timeout *schema-lock-cv*
                                                   *schema-lock-mutex*))
             (sb-sys:without-interrupts
               (push token *schema-write-lock-owners*)
               (decf *schema-write-lock-waiters*)
               (setf queued nil)
               (funcall on-acquired token)
               (sb-thread:condition-broadcast *schema-lock-cv*)))
           token)
      (sb-sys:without-interrupts
        (when queued
          (sb-thread:with-mutex (*schema-lock-mutex*)
            (decf *schema-write-lock-waiters*)
            (sb-thread:condition-broadcast *schema-lock-cv*)))))))

(defun release-schema-write-lock (token)
  (sb-sys:without-interrupts
    (sb-thread:with-mutex (*schema-lock-mutex*)
      (unless (member token *schema-write-lock-owners* :test #'eq)
        (error "schema write lock released by a non-owner"))
      (setf *schema-write-lock-owners*
            (delete token *schema-write-lock-owners* :test #'eq))
      (sb-thread:condition-broadcast *schema-lock-cv*)))
  (values))

(defun backend-holds-schema-read-lock-p (&optional (backend *backend*))
  (and backend (backend-transaction-schema-read-lock-held-p backend)))

(defun backend-holds-schema-write-lock-p (&optional (backend *backend*))
  (or *schema-write-lock-held*
      (and backend (backend-transaction-schema-write-token backend))))

(defun acquire-transaction-schema-write-lock (backend)
  "Retain the schema writer admission as long as a TRUNCATE holds relation gates."
  (unless (backend-transaction-schema-write-token backend)
    (when (or *schema-read-lock-held* (backend-holds-schema-read-lock-p backend))
      (ereport "25001" "schema changes cannot run inside an exported snapshot scope"))
    (acquire-schema-write-lock
     (lambda (token) (setf (backend-transaction-schema-write-token backend) token)))))

(defmacro with-schema-read-lock (&body body)
  "Hold a schema-stable view through BODY, blocking incompatible DDL."
  (let ((acquired (gensym "SCHEMA-READ-ACQUIRED-")))
    `(if (or (backend-holds-schema-write-lock-p) *schema-read-lock-held*
             (backend-holds-schema-read-lock-p))
         (progn ,@body)
         (let ((,acquired nil))
           (unwind-protect
                (progn
                  (acquire-schema-read-lock
                   (lambda () (setf ,acquired t)))
                  (let ((*schema-read-lock-held* t))
                    ,@body))
             (sb-sys:without-interrupts
               (when ,acquired
                 (release-schema-read-lock))))))))

(defmacro with-schema-write-lock (&body body)
  "Exclude exported snapshots while BODY changes schema.
Independent schema changers may overlap; relation/catalog locks order DDL."
  (let ((token (gensym "SCHEMA-WRITE-TOKEN-"))
        (acquired (gensym "SCHEMA-WRITE-ACQUIRED-")))
    `(cond
       ((backend-holds-schema-write-lock-p) (progn ,@body))
       ((or *schema-read-lock-held* (backend-holds-schema-read-lock-p))
        (ereport "25001"
                 "schema changes cannot run inside an exported snapshot scope"))
       (t
        (let ((,token nil)
              (,acquired nil))
          (unwind-protect
               (progn
                 (acquire-schema-write-lock
                  (lambda (owner)
                    (setf ,token owner
                          ,acquired t)))
                 (let ((*schema-write-lock-held* t))
                   ,@body))
            (sb-sys:without-interrupts
              (when ,acquired
                (release-schema-write-lock ,token)))))))))
