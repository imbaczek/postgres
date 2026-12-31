;;;; Assign real and virtual transaction identities and writable savepoint ancestors.

(in-package #:pg)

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

(defun assign-savepoint-xids (stack top-xid)
  "Assign outermost first without recursing on user nesting depth.
Heap versions and locks use TOP-XID. Only rollback needs the child
identity, and a released child has no independent commit."
  (let ((parent top-xid) (pending nil))
    (dolist (checkpoint stack)
      (let ((xid (backend-savepoint-outcome-xid checkpoint)))
        (when xid
          (setf parent xid)
          (return)))
      (push checkpoint pending))
    (dolist (checkpoint pending)
      (setf (backend-savepoint-parent-xid checkpoint) parent
            parent (assign-xid checkpoint)))))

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
