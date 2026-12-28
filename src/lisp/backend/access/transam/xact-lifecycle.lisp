;;;; xact-lifecycle.lisp -- Transaction and statement lifecycle, commit, and abort.

(in-package #:pg)

(defun oldest-xmin (&optional exclude-snapshot)
  "Capture the oldest XID protected by a snapshot or active transaction."
  (sb-thread:with-mutex (*xid-lock*)
    (let ((oldest *next-xid*))
      (dolist (xid *active-xids*)
        (when (< xid oldest)
          (setf oldest xid)))
      (let ((snapshot-xmin
              (oldest-active-snapshot-xmin exclude-snapshot)))
        (when (and snapshot-xmin (< snapshot-xmin oldest))
          (setf oldest snapshot-xmin)))
      oldest)))

;;; ---- per-backend transaction state ----

(defun get-current-top-xid ()
  "Return the backend's XID, allocating and publishing one to it if needed."
  (when (backend-role-changes *backend*)
    (ereport "0A000" "role changes cannot share a transaction with data or other catalog changes"))
  (or (backend-xid *backend*) (assign-xid *backend*)))

(defun get-current-xid ()
  "Assign any writable savepoint ancestors and return the heap owner."
  (let ((xid (get-current-top-xid)) (stack (backend-savepoints *backend*)))
    (when (and stack (not (backend-savepoint-outcome-xid (first stack))))
      (assign-savepoint-xids stack xid))
    xid))

(defun ensure-recovery-reader-identity (backend)
  "Register BACKEND's virtual reader ID, allocating one if needed.

A cached ID is enrolled again with the same value.  It belongs to the
transaction until cleanup and is not a durable XID."
  (sb-sys:without-interrupts
    (with-relation-registry ()
      (when (backend-xid backend)
        (error "recovery reader has a real transaction ID"))
      (let ((xid (or (backend-virtual-reader-xid backend)
                     (- (incf *recovery-reader-xid-counter*)))))
        (unless (and (integerp xid) (minusp xid))
          (error "invalid recovery reader identity"))
        (setf (gethash xid *recovery-reader-xids*) backend
              (backend-virtual-reader-xid backend) xid)
        xid))))

(defun get-current-reader-xid ()
  "Return an assigned real XID or a negative virtual reader ID on primary or recovery.
This does not force durable XID allocation.  Relation registration retains an
existing virtual owner after a write assigns a real XID."
  (or (backend-xid *backend*)
      (ensure-recovery-reader-identity *backend*)))

(defun refresh-statement-snapshot ()
  "Take a fresh snapshot after DDL has waited for prior table writers."
  (let ((snapshot (make-snapshot (backend-command-id *backend*))))
    (setf (backend-snapshot *backend*) snapshot)
    snapshot))

(defun ensure-transaction-snapshot (backend curcid)
  "Acquire BACKEND's retained snapshot once, atomically publishing its owner.

In recovery, enroll the virtual reader even if it has not accessed a relation."
  (when (recovery-in-progress-p)
    (ensure-recovery-reader-identity backend))
  ;; A writable RR transaction can switch to READ ONLY after taking its
  ;; snapshot. Keep the schema stable from the original horizon until export.
  (when (and (null (backend-transaction-snapshot backend))
             (backend-explicit backend)
             (not (backend-transaction-schema-write-token backend))
             (not (backend-transaction-schema-read-lock-held-p backend)))
    (if *schema-read-lock-held*
        (sb-sys:without-interrupts
          (sb-thread:with-mutex (*schema-lock-mutex*)
            (incf *schema-read-lock-count*)
            (setf (backend-transaction-schema-read-lock-held-p backend) t)))
        (acquire-schema-read-lock
         (lambda () (setf (backend-transaction-schema-read-lock-held-p backend) t)))))
  (or (backend-transaction-snapshot backend)
      (let ((registration (make-snapshot-registration))
            (installed nil))
        (unwind-protect
             (sb-sys:without-interrupts
               (let ((snapshot (make-snapshot curcid :register registration)))
                 (setf (backend-transaction-snapshot backend) snapshot
                       (backend-transaction-snapshot-registration backend)
                       registration
                       installed t)
                 snapshot))
          (unless installed
            (release-snapshot-registration registration))))))

(defun begin-transaction-snapshot (backend curcid statement-registration)
  "Return a per-statement view over BACKEND's stable transaction horizon.

The generated copier carries coverage and other value slots.  The view borrows
the retained snapshot's immutable XIP, sets CURCID, and clears sequence metadata."
  (let* ((retained (ensure-transaction-snapshot backend curcid))
         (snapshot (copy-snapshot retained)))
    (setf (snapshot-curcid snapshot) curcid
          (snapshot-sequence-database-oid snapshot) nil
          (snapshot-sequence-state-captured-p snapshot) nil
          (snapshot-sequence-states snapshot) nil)
    ;; The transaction registration protects the horizon until transaction
    ;; cleanup; register the statement view too so its dynamic lifetime follows
    ;; the existing WITH-STATEMENT-SNAPSHOT contract.
    (sb-thread:with-mutex (*xid-lock*)
      (register-active-snapshot snapshot statement-registration))
    snapshot))

(defun mark-dirty (relfilenode)
  (unless (member relfilenode (backend-dirty-relations *backend*) :test #'eql)
    (push relfilenode (backend-dirty-relations *backend*)))
  (values))

(defun backend-transaction-read-only-p (&optional (backend *backend*))
  "Use the current recovery role for a new transaction, as C StartTransaction does.
An idle backend may retain an old recovery flag after promotion. Active explicit
transactions keep their selected READ ONLY mode; the supported idle default is
READ WRITE outside recovery."
  (or (recovery-in-progress-p)
      (and backend (not (eq (backend-state backend) :idle))
           (backend-read-only backend))))

(defvar *statement-snapshot-override* nil
  "The Bind-time SELECT snapshot to use for this portal's Execute.")

(defun note-backend-command-id-used (&optional (backend *backend*))
  ;; ExecutorStart marks modifying commands even when no tuple qualifies.
  (setf (backend-used-command-id backend) (backend-command-id backend))
  (values))

(defun clear-backend-command-id-used (backend)
  (setf (backend-used-command-id backend) nil)
  (values))

(defun advance-used-backend-command-id (&optional (backend *backend*))
  ;; Sync completes a transaction command without completing a suspended portal.
  ;; A Parse or completed Execute may already have advanced past this mark.
  (when (eql (backend-used-command-id backend) (backend-command-id backend))
    (incf (backend-command-id backend)))
  (clear-backend-command-id-used backend))

(defvar *statement-command-start-advance-p* t)

(defun statement-start (registration &optional (advance-command-p *statement-command-start-advance-p*))
  "Start a statement and register its snapshot in REGISTRATION.
A portal override retains the Bind-time horizon and command ID for Execute.
Portal initialization can retain the current command ID by disabling advance."
  (let ((b *backend*))
    (when (eq (backend-state b) :aborted)
      (ereport "25P02"
               "current transaction is aborted, commands ignored until end of transaction block"))
    ;; A backend with a real or virtual XID cannot coordinate wraparound. For a
    ;; fresh RC snapshot, BEGIN-STATEMENT-SNAPSHOT checks the wrap gate
    ;; under its mutex through capture. Keep the early check before any
    ;; command advance or transaction start, and for reused horizons.
    (unless (or (recovery-in-progress-p)
                (and (not advance-command-p)
                     (eq (backend-state b) :in-progress)
                     (eq (backend-isolation-level b) :read-committed)
                     (null *statement-snapshot-override*)
                     (or (backend-virtual-reader-xid b) (backend-xid b))))
      (prepare-xid-wraparound-for-statement b))
    (setf (backend-read-only b) (backend-transaction-read-only-p b))
    (when (eq (backend-state b) :idle)
      (clear-backend-command-id-used b)
      (setf (backend-explicit b) nil
            (backend-command-id b) 0)
      (set-backend-state b :in-progress))
    (when (recovery-in-progress-p)
      (ensure-recovery-reader-identity b))
    (when advance-command-p (incf (backend-command-id b)))
    (let ((snap (cond
                  (*statement-snapshot-override*
                   (let ((snapshot (copy-snapshot *statement-snapshot-override*)))
                     (sb-thread:with-mutex (*xid-lock*)
                       (register-active-snapshot snapshot registration))
                     snapshot))
                  ((eq (backend-isolation-level b) :repeatable-read)
                   (begin-transaction-snapshot b (backend-command-id b) registration))
                  (t (begin-statement-snapshot b (backend-command-id b) registration)))))
      (setf (backend-first-snapshot-set b) t)
      (setf (backend-snapshot b) snap)
      snap)))

(defun release-backend-transaction-schema-lease (backend)
  (sb-sys:without-interrupts
    (when (backend-transaction-schema-read-lock-held-p backend)
      (setf (backend-transaction-schema-read-lock-held-p backend) nil)
      (release-schema-read-lock))))

(defun release-backend-transaction-snapshot (backend)
  (sb-sys:without-interrupts
    (let ((registration (backend-transaction-snapshot-registration backend)))
      (setf (backend-transaction-snapshot backend) nil
            (backend-transaction-snapshot-registration backend) nil)
      (unwind-protect
           (when registration (release-snapshot-registration registration))
        (release-backend-transaction-schema-lease backend))))
  (values))

(defun wal-logical-info-finish-backend (backend preserve-failed)
  "Like AtEOXact_LogicalCtl, avoid a shared update when nothing is pending.
Call outside the XID lock with interrupts masked, as reset may need the lock.
Only the owner can assign its real XID. A concurrent publisher replaces
immutable reporting state for an XID-free owner, so an exact match needs
no stores and cannot overwrite a newer publication. A mismatch or any
retained ownership requires a fresh check and transition under the lock."
  (let ((info *wal-logical-info*)
        (cache (backend-logical-info-cache backend)))
    ;; These pointers need not be sampled atomically. An old matching
    ;; pair can precede publication, and a mismatch takes the locked path.
    (sb-thread:barrier (:read))
    (unless (and (eq (backend-thread backend) sb-thread:*current-thread*)
                 (null (backend-xid backend))
                 (wal-logical-info-current-storage-p info)
                 (wal-logical-info-cache-valid-p cache)
                 (wal-logical-info-cache-current-p cache info))
      (sb-thread:with-mutex (*xid-lock*)
        (wal-logical-info-finish-backend-under-xid-lock backend preserve-failed))))
  (values))

(defun reset-backend-transaction (b)
  "Release transaction resources and return B to idle.
Detach the WAL obligation without modifying it, so a lexical owner can retain it.

The transaction completion path releases any real XID before this final virtual
reader release.  Mask interrupts until cleanup and the idle transition finish,
so no interrupt can discard the owner of a virtual ID or its relation locks."
  (sb-sys:without-interrupts
    (clear-backend-command-id-used b)
    (setf (backend-deferred-foreign-key-checks b) nil
          (backend-foreign-key-constraint-modes b) nil
          (backend-savepoints b) nil
          (backend-virtual-relation-reads b) nil
          (backend-heap-undo-log b) nil
          (backend-maintenance-changes b) nil
          (backend-maintenance-aborted-changes b) nil)
    (when (backend-logical-spool b)
      (close-logical-spool (backend-logical-spool b))
      (setf (backend-logical-spool b) nil))
    (discard-transaction-replacements b)
    (release-transaction-relation-locks b)
    (when (backend-transaction-schema-write-token b)
      (release-schema-write-lock (backend-transaction-schema-write-token b))
      (setf (backend-transaction-schema-write-token b) nil))
    (expire-transaction-exported-snapshots b)
    (release-backend-transaction-snapshot b)
    (when (backend-virtual-reader-xid b)
      (release-xid (backend-virtual-reader-xid b) b))
    (wal-logical-info-finish-backend b (eq b *preserve-failed-logical-info-backend*))
    (setf (backend-explicit b) nil
          (backend-implicit-query-block b) nil
          (backend-isolation-level b) :read-committed
          (backend-read-only b) (recovery-in-progress-p)
          (backend-command-id b) 0
          (backend-snapshot b) nil
          (backend-first-snapshot-set b) nil
          (backend-dirty-relations b) '()
          (backend-role-changes b) nil
          (backend-catalog-transaction b) nil
          (backend-portal-routine-catalog b) nil
          (backend-portal-routine-accept-pending-p b) nil
          (backend-last-invoked-routine-descriptor b) nil
          (backend-wal-obligation b) nil
          (backend-logical-change-bytes b) 0)
    (set-backend-state b :idle))
  (values))

(defvar *preserve-failed-extended-portals* nil)

(defun prepare-backend-portal-transaction-end (backend &optional commit-p)
  ;; Retire portals before transaction resources; incomplete cleanup prevents
  ;; commit, while abort can continue with the remaining cleanup paths.
  (when (and commit-p (fboundp 'prepare-extended-holdable-portals))
    (handler-case (funcall 'prepare-extended-holdable-portals backend)
      (error (condition)
        (unless (fatal-error-p condition) (abort-transaction))
        (error condition))))
  (when (fboundp 'extended-clear-portals-for-backend)
    (let ((pending (funcall 'extended-clear-portals-for-backend backend
                            :discard-observations-p (not commit-p)
                            :retain-pending-hold-p commit-p)))
      (when (and pending commit-p)
        (ereport "58030" "query execution cleanup remains incomplete"))))
  (values))

(defun finish-backend-transaction (backend commit-p)
  "Reset BACKEND and restore transaction-local settings atomically.
On commit, retire the saved settings snapshot; abort leaves it for whole-table undo."
  (sb-sys:without-interrupts
    (let ((*backend* backend))
      (reset-backend-transaction backend)
      ;; Portal resources retire before COMMIT enters WAL or ABORT releases XID locks.
      (session-finish-transaction-settings commit-p)
      (when commit-p
        (when (fboundp 'publish-extended-held-portals)
          (funcall 'publish-extended-held-portals backend))
        (setf (backend-settings-transaction-start backend) nil))))
  (values))

(defun finish-committed-transaction (backend xid)
  ;; An absent XID needs no release. Retire resources even when WAL is
  ;; poisoned, without changing CLOG. An incomplete cleanup fail-stops after
  ;; releasing the mutex; keep the first error.
  (let ((complete nil)
        (failure nil))
    (sb-sys:without-interrupts
      (unwind-protect
           (handler-bind ((error (lambda (condition) (unless failure (setf failure condition)))))
             (unwind-protect
                  (when xid (release-xid xid))
               ;; Use the raw mutex to retire private references even if WAL is
               ;; poisoned.  This does not clear poison; any future remote wait
               ;; must run outside this mutex.
               (sb-thread:with-mutex (*wal-lock*)
                 (finish-backend-transaction backend t)))
             (setf complete t))
        (unless complete
          (suppress-backend-frontend-output backend :committed-cleanup-failure)
          (wal-fail-stop
           (or failure
               (make-condition 'simple-error
                               :format-control "Committed transaction cleanup exited before completion"
                               :format-arguments nil)))))))
  (values))

(defun synchronous-commit-policy ()
  "Capture the session policy at the caller's commit publication boundary."
  (session-synchronous-commit-policy))

(defun wait-for-committed-wal-obligation
    (backend obligation mode &optional (end (and obligation (transaction-wal-obligation-user-end obligation))))
  "Wait for the supplied locally committed terminal boundary.
END defaults to the user commit end; no-XID final DDL supplies its catalog end.
A changed source or abnormal exit suppresses frontend output, as does
termination; cancellation and timeout are handled after committed cleanup.
The caller keeps interrupts masked and retains any XID until cleanup."
  (when (and mode obligation
             (or (transaction-wal-obligation-source-changed-p obligation)
                 end))
    (let ((complete nil))
      (unwind-protect
           (let ((outcome
                   (if (transaction-wal-obligation-source-changed-p obligation)
                       :source-changed
                       (sync-replication-wait
                        backend end
                        mode (transaction-wal-obligation-source-id obligation)))))
             (ecase outcome
               ((:acknowledged :disabled :cancelled :timeout))
               ((:terminated :source-changed)
                (suppress-backend-frontend-output backend outcome)))
             (setf complete t)
             outcome)
        (unless complete
          (suppress-backend-frontend-output backend :abnormal-commit-wait))))))

(defun finish-synchronous-commit-response (backend outcome)
  "Handle the wait outcome after committed transaction cleanup.
Cancellation or timeout warns that remote replication is uncertain; termination
and source change close the connection. The warning bypasses the DDL response
queue after local cleanup. An incomplete response suppresses output."
  (let ((complete nil))
    (unwind-protect
         (progn
           (case outcome
             ((:cancelled :timeout)
              (let ((*logical-ddl-responses-deferred-p* nil))
                (when (backend-stream backend)
                  (send-notice
                   (backend-stream backend)
                   (format nil "canceling wait for synchronous replication due to ~a; the transaction has already committed locally, but might not have been replicated to the standby"
                           (if (eq outcome :timeout) "statement timeout" "user request"))
                   "WARNING"))))
             (:terminated (deliver-backend-termination backend))
             (:source-changed
              (ereport-fatal "08006" "replication source changed after local commit")))
           (setf complete t))
      (unless complete
        (suppress-backend-frontend-output backend :abnormal-commit-response))))
  (values))

(defun check-backend-frontend-output ()
  "End the backend before reading another request when output is suppressed."
  (when (and *backend* (backend-frontend-output-suppressed-reason *backend*))
    (ereport-fatal "08006" "connection closed after unconfirmed synchronous commit"))
  (values))

(defun backend-final-ddl-committed-p (backend)
  "Test whether this backend crossed the durable final DDL catalog boundary."
  (let ((context (backend-wal-obligation backend)))
    (and context (transaction-wal-obligation-final-ddl-p context))))

(defun finish-failed-final-ddl (backend)
  "Suppress output after failed final DDL completion.
Abort an in-progress XID when WAL is healthy; poisoned WAL uses indeterminate
committed cleanup instead. The catalog publication remains durable.
The caller keeps interrupts masked through this cleanup."
  (suppress-backend-frontend-output backend :abnormal-ddl-completion)
  (when (or (backend-xid backend) (not (eq (backend-state backend) :idle)))
    (if (and (backend-xid backend) (not *wal-poisoned*))
        (abort-transaction)
        (finish-committed-transaction backend (backend-xid backend))))
  (values))

(defun commit-final-ddl-without-xid (backend)
  "Wait for the final DDL catalog end without an XID.
BACKEND must retain its prepared, published DDL context and captured policy.
Unlike C's no-XID path, this catalog boundary can require a remote wait.
Run outside publication locks, clean up the transaction, then handle the outcome."
  (let* ((context (backend-wal-obligation backend))
         (outcome nil))
    (sb-sys:without-interrupts
      (unwind-protect
           (setf outcome
                 (wait-for-committed-wal-obligation
                  backend context (commit-policy-remote-wait (transaction-wal-obligation-ddl-policy context))
                  (transaction-wal-obligation-final-ddl-end context)))
        (finish-committed-transaction backend nil))
      (finish-synchronous-commit-response backend outcome)))
  (values))

;; Check the accepted historical facts against this call and its observed
;; durable callback and captured local requirement. An asynchronous receipt can
;; record an exact end without durability proof or a durable callback. A no-WAL
;; receipt has neither end nor proof, even when CLOG was synced directly.

(defun validate-wal-commit-receipt
    (receipt accepted xid source end durable-end wal-ready-p &optional (local-durability :flush))
  (unless (and (member local-durability '(:flush :async))
               (wal-commit-receipt-p receipt)
               (eq receipt accepted)
               (eql xid (wal-commit-receipt-xid receipt))
               (eql source (wal-commit-receipt-source-id receipt))
               (eql end (wal-commit-receipt-terminal-end receipt))
               (if wal-ready-p
                   (and (typep end '(integer 1 18446744073709551615))
                        (if (wal-commit-receipt-wal-durable-p receipt)
                            (and (eq t (wal-commit-receipt-wal-durable-p receipt))
                                 (eql end durable-end))
                            (and (eq :async local-durability) (null durable-end))))
                   (and (null end) (null durable-end)
                        (null (wal-commit-receipt-wal-durable-p receipt)))))
    (ereport-fatal "XX000" "invalid commit acceptance receipt"))
  receipt)

;; Capture the source for every WAL-ready XID, creating a remote obligation
;; only when its effects require one.  Guard the whole storage call, receipt
;; consumption and wait: after an irreversible commit, errors or nonlocal
;; exits suppress frontend output and still perform committed cleanup.

(defun commit-role-only-transaction (backend)
  (prepare-backend-final-ddl backend)
  (let ((context (backend-wal-obligation backend))
        (complete nil))
    (sb-sys:without-interrupts
      (unwind-protect
           (multiple-value-prog1
               (sb-sys:allow-with-interrupts
                 (sb-sys:with-local-interrupts
                   (commit-catalog-role-changes backend)
                   (commit-final-ddl-without-xid backend)))
             (setf complete t))
        (when (and (not complete) (transaction-wal-obligation-final-ddl-p context))
          (finish-failed-final-ddl backend))))))

(defun commit-transaction ()
  (let ((catalog-transaction (backend-catalog-transaction *backend*)))
    (when (and catalog-transaction (catalog-transaction-has-changes-p catalog-transaction))
      (unless *wal-ready*
        (ereport "0A000" "transactional catalog publication requires native WAL"))
      (when (backend-role-changes *backend*)
        (ereport "0A000" "catalog and role changes cannot share a transaction"))
      (get-current-xid)))
  (when (backend-deferred-foreign-key-checks *backend*)
    (handler-case (run-deferred-foreign-key-checks)
      (error (condition)
        (unless (fatal-error-p condition) (abort-transaction))
        (error condition))))
  (ensure-exported-snapshot-scope-can-end *backend*)
  (prepare-backend-portal-transaction-end *backend* t)
  (let ((b *backend*))
    (when (backend-role-changes b)
      (return-from commit-transaction (commit-role-only-transaction b)))
    (if (backend-xid b)
        (let ((changes
                (when (and *wal-ready* (backend-logical-spool b)
                           (not (catalog-transaction-captured-ddl-p (backend-catalog-transaction b))))
                  (logical-preflight-spool (backend-logical-spool b)))))
          ;; Validate the spool before publishing any WAL batch. Subsequent I/O
          ;; failure during WAL insertion follows the normal critical-failure path.
          ;; Keep the XID through acceptance or local storage apply. Mask interrupts
          ;; across publication and lexical ownership of cleanup.  A poisoned WAL can
          ;; leave the outcome indeterminate: retire resources without inventing
          ;; a CLOG commit or abort.
          (multiple-value-bind (obligation source)
              (when *wal-ready*
                (if (or (backend-logical-spool b) (backend-own-wal-effects-p b))
                    (prepare-backend-wal-obligation b)
                    (values nil (nth-value 0 (sync-replication-configuration-state)))))
            (sb-sys:without-interrupts
              (let* ((irreversible nil) (accepted nil) (durable-end nil) (completion-safe nil)
                                        ;; XID-bearing DDL waits for its user commit with the captured DDL policy.
                                        ;; Its published catalog boundary forces local flush, without
                                        ;; changing the request or adding a remote wait.
                                        (policy (if (backend-final-ddl-committed-p b)
                                                    (transaction-wal-obligation-ddl-policy (backend-wal-obligation b))
                                                    (synchronous-commit-policy)))
                                        (local-durability (if (or (catalog-transaction-has-changes-p (backend-catalog-transaction b))
                                                                  (backend-final-ddl-committed-p b)
                                                                  (commit-policy-remote-wait policy))
                                                              :flush (commit-policy-local-durability policy)))
                                        (outcome nil)
                                        (wal-ready-at-entry-p *wal-ready*)
                                        (xid (backend-xid b)))
                (unwind-protect
                     (unwind-protect
                          (multiple-value-bind (end receipt)
                              (commit-backend-wal
                               b xid
                               (lambda (end)
                                 (declare (ignore end))
                                 ;; WAL publication completes CLOG before this callback.
                                 ;; Without WAL, write and sync the status here.
                                 (unless wal-ready-at-entry-p
                                   (clog-set xid +clog-committed+ :fsync t))
                                 (setf irreversible t))
                               changes source local-durability
                               (lambda (end)
                                 (setf irreversible t durable-end end)
                                 (record-transaction-wal-boundary obligation source end nil))
                               (lambda (receipt)
                                 (setf irreversible t accepted receipt)))
                            ;; A normal storage return is postcommit even if its receipt is malformed.
                            (setf irreversible t)
                            (validate-wal-commit-receipt
                             receipt accepted xid source end durable-end wal-ready-at-entry-p
                             local-durability)
                            (publish-maintenance-changes b t)
                            (setf outcome (wait-for-committed-wal-obligation
                                           b obligation (commit-policy-remote-wait policy)))
                            (setf completion-safe t))
                       ;; A pre-publication rejection can return an error normally.
                       ;; Suppress output only when the outcome may be committed.
                       (when (and (or irreversible (and wal-ready-at-entry-p *wal-poisoned*))
                                  (not completion-safe))
                         (suppress-backend-frontend-output b :invalid-commit-receipt)))
                  (when (or irreversible (and wal-ready-at-entry-p *wal-poisoned*))
                    (finish-committed-transaction b xid)))
                (finish-synchronous-commit-response b outcome)))))
        (if (backend-final-ddl-committed-p b)
            (commit-final-ddl-without-xid b)
            (finish-backend-transaction b t))))
  (values))

(defun abort-transaction ()
  (ensure-exported-snapshot-scope-can-end *backend*)
  (let* ((b *backend*) (xid (backend-xid b)))
    (unwind-protect
         (prepare-backend-portal-transaction-end b)
      (sb-sys:without-interrupts
        (unwind-protect
             (when xid
               (abort-savepoint-attempts b)
               (cond
                 (*wal-ready* (wal-publish-abort xid))
                 ((= (clog-get xid) +clog-in-progress+)
                  (clog-set xid +clog-aborted+ :fsync t)))
               (when (and (not *wal-poisoned*) (= (clog-get xid) +clog-aborted+))
                 (publish-maintenance-changes b nil)))
          (unwind-protect
               (when xid (release-xid xid))
            (finish-backend-transaction b nil))))))
  (values))

(defun abort-transaction-block ()
  "Abort resources immediately while retaining the explicit failed-block status."
  (let ((explicit (backend-explicit *backend*)))
    (when (and explicit (backend-savepoints *backend*))
      (abort-savepoint-attempts *backend* (first (backend-savepoints *backend*)))
      (set-backend-state *backend* :aborted)
      (return-from abort-transaction-block (values)))
    (let ((*preserve-failed-extended-portals* explicit)
          (*preserve-failed-logical-info-backend* (and explicit *backend*)))
      (abort-transaction))
    (when explicit
      (setf (backend-explicit *backend*) t)
      (set-backend-state *backend* :aborted)))
  (values))

(defun end-backend-session ()
  "Abort any transaction still open when a client disconnects.

A backend that vanishes mid-transaction must not leave its XID in
*active-xids*; otherwise another session waiting on a conflicting unique
key would block forever, and aborted heap changes would never be
reclaimable. Idle maintenance readers must also release their virtual XID
and relation registrations."
  (when *backend*
    (unwind-protect
         (when (or (backend-xid *backend*)
                   (backend-virtual-reader-xid *backend*)
                   (not (eq (backend-state *backend*) :idle)))
           (abort-transaction))
      (wal-cleanup-backend-physical-slots *backend*))))

(defun transaction-status-char ()
  (case (and *backend* (backend-state *backend*))
    (:in-progress #\T)
    (:aborted #\E)
    (t #\I)))

;;; ---- startup ----

(defun xact-init (&key initialize)
  (ensure-directories-exist (pgdata-path "global/pg_control"))
  (ensure-directories-exist (pgdata-path "base/dummy"))
  (let ((version-file (pgdata-path "PG_VERSION")))
    (unless (probe-file version-file)
      (with-open-file (s version-file
                         :direction :output
                         :if-exists :supersede
                         :if-does-not-exist :create
                         :element-type 'character)
        (format s "16~%")
        (finish-output s)
        (sb-posix:fsync (sb-sys:fd-stream-fd s)))))
  (let* ((saved-next-xid (load-next-xid))
         (next-xid (canonical-next-full-xid
                    (max saved-next-xid (1+ (or *wal-xid-reserved-through* 2))))))
    (when (> next-xid +max-xid-one-past+)
      (error "transaction ID space exhausted"))
    (setf *xid-batch-end* next-xid
          *next-xid* next-xid
          *xid-wrap-pending* nil
          *xid-wrap-completed-through* nil)
    ;; Persist the initial control state too. A missing control file on a later
    ;; startup then cannot be mistaken for a fresh data directory.
    (when (or (not (probe-file (control-path))) (/= saved-next-xid next-xid))
      (save-next-xid))
    (let ((marker (load-xid-wrap-marker)))
      (when marker
        (unless (and (= marker next-xid)
                     (first-normal-xid-of-epoch-p next-xid))
          (error "XID wrap marker ~a does not match next XID ~a"
                 marker next-xid))
        (setf *xid-wrap-pending* t))))
  (clog-init :initialize initialize)
  (clog-recover *next-xid*)
  (values))
