;;;; xact-xid.lisp -- Full XID arithmetic, wraparound, and allocation.

(in-package #:pg)

(defun first-normal-xid-of-epoch-p (xid)
  (and (>= xid +xid-cycle+)
       (= (mod xid +xid-cycle+) +first-normal-xid+)))

(defun xid-next-epoch-boundary (xid)
  (+ (* (1+ (floor xid +xid-cycle+)) +xid-cycle+)
     +first-normal-xid+))

(defun canonical-next-full-xid (xid)
  "Round a reservation end past special low IDs; preserve the exhaustion sentinel."
  (unless (typep xid '(integer 3 18446744073709551616))
    (error "invalid FullXID reservation end"))
  (if (= xid +max-xid-one-past+) xid
      (+ xid (max 0 (- +first-normal-xid+ (mod xid +xid-cycle+))))))

(defun xid-reservation-end (next-xid)
  (unless (and (typep next-xid '(integer 3 18446744073709551615))
               (>= (mod next-xid +xid-cycle+) +first-normal-xid+))
    (error "cannot reserve a batch from a special or exhausted FullXID"))
  (canonical-next-full-xid
   (min +max-xid-one-past+ (xid-next-epoch-boundary next-xid) (+ next-xid 1000))))

(defun xid-epoch-start (xid)
  (+ (* (floor xid +xid-cycle+) +xid-cycle+)
     +first-normal-xid+))

(defun next-full-xid ()
  (sb-thread:with-mutex (*xid-lock*)
    *next-xid*))

(defun advance-full-xid (xid)
  "Advance a FullTransactionId, skipping the three special low XIDs."
  (if (= xid +max-xid+)
      +max-xid-one-past+
      (let ((next (1+ xid)))
        (loop while (< (mod next +xid-cycle+) +first-normal-xid+)
              do (incf next))
        next)))

(declaim (sb-ext:maybe-inline full-xid-from-32))

(defun full-xid-from-32 (xid &optional (reference *next-xid*))
  "Reconstruct the current-cycle FullTransactionId for a stored XID.

Old-cycle heap XIDs are frozen before their low 32 bits can be reused."
  (let ((xid (logand xid +xid-mask+)))
    (if (or (< xid +first-normal-xid+) (<= 0 reference (1- +xid-cycle+)))
        xid
        (let* ((epoch (floor reference +xid-cycle+))
               (candidate (+ (* epoch +xid-cycle+) xid)))
          (when (and (plusp epoch) (>= candidate reference))
            (decf candidate +xid-cycle+))
          candidate))))

(defun xid-wrap-marker-path ()
  (pgdata-path "global/pg_xid_wrap_pending"))

(defun load-xid-wrap-marker ()
  (let ((path (xid-wrap-marker-path)))
    (when (probe-file path)
      (with-open-file (s path :direction :input :if-does-not-exist nil)
        (let ((line (and s (read-line s nil nil))))
          (or (and line (parse-integer line :junk-allowed nil))
              (error "invalid XID wrap marker ~a" path)))))))

(defun save-xid-wrap-marker (boundary &key (fsync-function #'sb-posix:fsync)
                                        (rename-function #'sb-posix:rename)
                                        (fsync-directory-function
                                         #'fsync-directory))
  (with-atomic-output (stream
                       (xid-wrap-marker-path)
                       (pgdata-path "global/pg_xid_wrap_pending.tmp")
                       (pgdata-path "global/")
                       :fsync-function fsync-function
                       :rename-function rename-function
                       :fsync-directory-function fsync-directory-function)
    (format stream "~a~%" boundary)))

(defun delete-xid-wrap-marker (&key (fsync-directory-function
                                     #'fsync-directory))
  (let ((path (xid-wrap-marker-path)))
    (when (probe-file path)
      (delete-file path)
      (funcall fsync-directory-function (pgdata-path "global/"))))
  (values))

;; Match varsup.c's emergency margin below the half-range XID limit.
;; Every legal autovacuum freeze age must be reachable before this stop.
(defconstant +manual-vacuum-xid-stop-age+ (- #x7fffffff 3000000))

(declaim (ftype function catalog-oldest-relfrozenxid))

(defun active-xids-empty-p ()
  (sb-thread:with-mutex (*xid-lock*)
    (null *active-xids*)))

(defun xid-wrap-users-empty-under-relation-lock-p ()
  (and (zerop (hash-table-count *recovery-reader-xids*))
       (active-xids-empty-p)))

(defun xid-wrap-users-empty-p ()
  "Return true when both virtual readers and real XIDs have drained.

Take the relation lock before the XID lock, as in transaction cleanup."
  (with-relation-registry ()
    (xid-wrap-users-empty-under-relation-lock-p)))

(defun wait-for-no-active-xids ()
  "Wait for both real XIDs and virtual readers to leave the relation registry."
  (with-relation-registry ()
    (loop until (xid-wrap-users-empty-under-relation-lock-p)
          do (check-for-interrupts)
             (wait-for-relation-change)))
  (values))

(defun active-snapshots-empty-p ()
  (sb-thread:with-mutex (*snapshot-count-lock*)
    (zerop *active-snapshots*)))

(defun request-snapshot-drain-notification ()
  "Under the queue mutex, arm a broadcast only if snapshots remain.
The count lock serializes this request with the last release. Holding the
queue mutex until the wait prevents that release from waking us early."
  (sb-thread:with-mutex (*snapshot-count-lock*)
    (and (plusp *active-snapshots*)
         (setf *snapshot-drain-requested-p* t))))

(defun wait-for-no-active-snapshots ()
  "Wait until no registered snapshots remain, checking interrupts on retry.
Recheck after each wakeup because another snapshot may have registered."
  (loop until (active-snapshots-empty-p)
        do (check-for-interrupts)
           (sb-thread:with-mutex (*snapshot-cv-mutex*)
             (when (request-snapshot-drain-notification)
               (condition-wait-with-timeout *snapshot-cv*
                                            *snapshot-cv-mutex*))))
  (values))

(defun xid-wraparound-failed-error ()
  (ereport-fatal "XX001"
                 "XID wraparound failed; the server is shutting down"))

(defun signal-xid-wraparound-shutdown ()
  (when (fboundp 'request-fast-shutdown)
    (funcall (symbol-function 'request-fast-shutdown)))
  (values))

(defun fail-xid-wraparound (condition shutdown-function)
  (let ((first-failure nil))
    (sb-thread:with-mutex (*xid-wrap-lock*)
      (unless *xid-wrap-failure*
        (setf *xid-wrap-failure* condition
              first-failure t))
      ;; Keep the gate closed. The marker and next-XID boundary make recovery
      ;; safe after restart, even if heap or CLOG changes were only partial.
      (setf *xid-wrap-pending* t)
      (sb-thread:condition-broadcast *xid-wrap-cv*))
    (when first-failure
      (ignore-errors (funcall shutdown-function))))
  (values))

(defun complete-xid-wraparound
    (&key (load-marker-function #'load-xid-wrap-marker)
       (save-next-xid-function #'save-next-xid)
       (save-marker-function #'save-xid-wrap-marker)
       (wait-for-xids-function #'wait-for-no-active-xids)
       (wait-for-snapshots-function #'wait-for-no-active-snapshots)
       (freeze-function #'freeze-all-heap-xids)
       (reset-clog-function #'clog-reset)
       (delete-marker-function #'delete-xid-wrap-marker)
       (shutdown-function #'signal-xid-wraparound-shutdown))
  "Freeze the previous XID cycle before reusing its 32-bit tuple IDs."
  (let ((completed nil))
    (handler-case
        (sb-thread:with-mutex (*xid-wrap-work-lock*)
          (sb-thread:with-mutex (*xid-wrap-lock*)
            (when *xid-wrap-failure*
              (xid-wraparound-failed-error)))
          (let* ((boundary (sb-thread:with-mutex (*xid-lock*) *next-xid*))
                 (marker (funcall load-marker-function))
                 (needed (or marker
                             (and (first-normal-xid-of-epoch-p boundary)
                                  (not (eql boundary
                                            *xid-wrap-completed-through*))))))
            (when needed
              (unless (first-normal-xid-of-epoch-p boundary)
                (error "XID wrap marker does not match the next FullTransactionId"))
              (when (and marker (/= marker boundary))
                (error "XID wrap marker ~a does not match next XID ~a"
                       marker boundary))
              ;; Feedback publication uses this same WAL lock and cannot add
              ;; an old horizon once allocation reaches BOUNDARY. A marker
              ;; means the heap or CLOG may already have changed.
              (when (< (wal-limit-xmin-by-physical-feedback
                        boundary :include-senders t :include-catalog t)
                       boundary)
                (when marker
                  (error "XID wrap in progress conflicts with retained physical feedback"))
                (return-from complete-xid-wraparound :feedback-blocked))
              (sb-thread:with-mutex (*xid-wrap-lock*)
                (setf *xid-wrap-pending* t))
              ;; Persist the boundary before publishing the marker. No XID from
              ;; the new epoch is handed out before recovery can finish.
              (sb-thread:with-mutex (*xid-lock*)
                (setf *xid-batch-end* boundary)
                (funcall save-next-xid-function))
              (unless marker
                (funcall save-marker-function boundary))
              (funcall wait-for-xids-function)
              (funcall wait-for-snapshots-function)
              (funcall freeze-function
                       (1- (floor boundary +xid-cycle+)))
              (check-for-interrupts)
              (funcall reset-clog-function)
              (check-for-interrupts)
              (funcall delete-marker-function)
              (sb-thread:with-mutex (*xid-wrap-lock*)
                (setf *xid-wrap-completed-through* boundary
                      *xid-wrap-pending* nil)
                (sb-thread:condition-broadcast *xid-wrap-cv*))
              (setf completed t))))
      (error (condition)
        (fail-xid-wraparound condition shutdown-function)
        (if *backend*
            (xid-wraparound-failed-error)
            (error condition))))
    ;; If cancellation arrives after the durable transition, the wrap is safe;
    ;; report it as an ordinary canceled statement after opening the gate.
    (when completed
      (check-for-interrupts))
    (values)))

(defun backend-holds-query-snapshot-p (backend)
  "Allow BACKEND to run while it holds a query snapshot that XID wraparound must drain."
  (some (lambda (owner)
          (let ((registration (query-execution-owner-snapshot-registration owner)))
            (and (eq backend (query-execution-owner-backend owner))
                 (or (snapshot-registration-active-p registration)
                     (snapshot-registration-releasing-p registration)))))
        (query-execution-owners-for-backend backend)))

(defun backend-xid-wrap-resource-free-p (backend)
  "Return true if BACKEND holds no resource that wraparound must drain.

Both wraparound waiting and coordinator selection use this test.  A backend
holding a portal snapshot must be allowed to run so it can release its pin."
  (and (null (backend-xid backend))
       (null (backend-virtual-reader-xid backend))
       (null (backend-transaction-snapshot backend))
       (not (backend-holds-query-snapshot-p backend))))

(defun wait-for-xid-wraparound (backend &optional ready-function)
  (loop
    do (sb-thread:with-mutex ((briefly-wait-for-mutex *xid-wrap-lock*))
         (when *xid-wrap-failure*
           (xid-wraparound-failed-error))
         ;; Real XIDs, virtual IDs and retained snapshots must drain before
         ;; wraparound. Let their owners run so they can end; ASSIGN-XID still
         ;; refuses a new writer at the epoch edge.
         (if (and *xid-wrap-pending*
                  (backend-xid-wrap-resource-free-p backend))
             (with-backend-wait-state (backend backend-wraparound-waiting t)
               (check-for-interrupts)
               (condition-wait-with-timeout *xid-wrap-cv* *xid-wrap-lock*))
             (return-from wait-for-xid-wraparound
               (if ready-function
                   (funcall ready-function)
                   (values)))))
       (values)))

(defun prepare-xid-wraparound-for-statement (backend)
  ;; Do not make a transaction with a real XID, virtual reader ID or retained
  ;; snapshot coordinate wraparound: it would wait for its own resources.
  ;; Startup checks for an interrupted freeze. During normal operation only
  ;; an epoch boundary can start one. Allocation rechecks under the XID lock
  ;; if another backend advances the counter after this observation.
  (when (and (first-normal-xid-of-epoch-p (next-full-xid))
             (backend-xid-wrap-resource-free-p backend))
    (let ((should-coordinate
            (sb-thread:with-mutex (*xid-wrap-lock*)
              (and (not *xid-wrap-pending*)
                   (not *xid-wrap-failure*)))))
      (when should-coordinate
        (complete-xid-wraparound))))
  (wait-for-xid-wraparound backend))

(defun begin-statement-snapshot (backend curcid registration)
  (flet ((capture () (make-snapshot curcid :register registration)))
    (declare (dynamic-extent #'capture))
    (let ((snapshot (wait-for-xid-wraparound backend #'capture)))
      (wal-test-pause-once :after-statement-snapshot)
      snapshot)))

(defun xid-check-allocation-under-lock (oldest-relfrozenxid)
  ;; A waiter may have passed its first health check before another writer failed.
  (when *wal-ready* (wal-check-healthy))
  (when (> *next-xid* +max-xid+)
    (ereport-fatal "54000" "transaction ID space exhausted"))
  (when (and oldest-relfrozenxid
             (>= (- *next-xid* oldest-relfrozenxid) +manual-vacuum-xid-stop-age+))
    (ereport "55000" "transaction ID allocation stopped because manual VACUUM is required"))
  (when (and (first-normal-xid-of-epoch-p *next-xid*)
             (not (eql *next-xid* *xid-wrap-completed-through*)))
    (ereport "55000" "transaction ID wraparound is waiting for a safe tuple freeze; retry the statement")))

(defun xid-check-allocation-owner (owner)
  "Reject reassignment and orphaned savepoint identities."
  (etypecase owner
    (null)
    (backend
     (when (backend-xid owner) (error "backend already owns a transaction ID")))
    (backend-savepoint
     (unless (and *backend* (backend-xid *backend*) (backend-savepoint-parent-xid owner)
                  (not (backend-savepoint-outcome-xid owner)))
       (error "invalid child transaction owner"))))
  (values))

(defvar *maintenance-recovery-floor* nil)

(defun maintenance-recovery-floor-under-lock ()
  "Return the first writable FullXID in this server process."
  (or *maintenance-recovery-floor*
      (setf *maintenance-recovery-floor* *next-xid*)))

(defun maintenance-recovery-xid-floor ()
  (sb-thread:with-mutex (*xid-lock*)
    (or *maintenance-recovery-floor* *next-xid*)))

(defun xid-allocate-under-lock (&optional owner)
  "Assign an XID and fix its logical capture decision under the XID lock.
Logical level always captures. At replica level, shared logical info, capture
force, live slots, an arming slot or an unknown live-slot count require capture.
The decision stays with the XID as its mutations arrive.
When OWNER is a backend, publish its XID with the active registration and next
counter under the XID lock and interrupt mask, so cleanup can find it."
  (xid-check-allocation-owner owner)
  ;; Savepoint children never own row versions. The active top-level
  ;; transaction already protects their epoch and owns logical capture.
  (when (backend-savepoint-p owner)
    (sb-sys:without-interrupts
      (maintenance-recovery-floor-under-lock)
      (let ((xid *next-xid*))
        (setf *next-xid* (advance-full-xid xid)
              (backend-savepoint-outcome-xid owner) xid)
        (return-from xid-allocate-under-lock xid))))
  (when owner (wal-logical-info-initialize-backend-under-xid-lock owner))
  (let* ((xid *next-xid*)
         (next (advance-full-xid xid))
         (link (list xid))
         (capture (or (eq *wal-level* :logical)
                      (wal-logical-info-capture-under-xid-lock-p)
                      *logical-capture-force*
                      (not (eql *logical-capture-live-slots* 0))
                      (plusp (hash-table-count *logical-capture-arming*)))))
    (sb-sys:without-interrupts
      (maintenance-recovery-floor-under-lock)
      (setf (gethash xid *logical-capture-xid-modes*) (if capture :capture :skip)
            (cdr link) *active-xids*
            *active-xids* link
            *next-xid* next)
      (when owner (setf (backend-xid owner) xid
                        (gethash xid *active-xid-backends*) owner)))
    xid))

(defun assign-xid (&optional owner)
  "Allocate an XID, optionally publishing it to OWNER before releasing the XID lock.
A savepoint owner uses its parent's active registration. Without an owner, the caller remains responsible for releasing the active XID."
  (prevent-recovery-write "transaction ID assignment")
  (when *wal-ready* (wal-check-healthy))
  (let ((oldest (catalog-oldest-relfrozenxid)))
    (sb-thread:with-mutex (*xid-lock*)
      (xid-check-allocation-owner owner)
      (xid-check-allocation-under-lock oldest)
      (when (< *next-xid* *xid-batch-end*)
        (return-from assign-xid (xid-allocate-under-lock owner)))
      (unless *wal-ready*
        ;; Standalone storage use retains the pre-WAL file durability contract.
        (let ((*xid-batch-end* (xid-reservation-end *next-xid*))) (save-next-xid))
        (setf *xid-batch-end* (xid-reservation-end *next-xid*))
        (return-from assign-xid (xid-allocate-under-lock owner))))
    ;; Never acquire WAL while holding XID; checkpoints take WAL then XID.
    (xid-assign-with-wal-reservation oldest owner)))
