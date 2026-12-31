;;;; Build statement snapshots from the settled XID horizon and local or replayed membership.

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
             (with-observed-mutex (:wal-snapshot (briefly-wait-for-mutex *wal-lock*))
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
    (declare (dynamic-extent #'capture))
    (if (and *wal-ready* (not (recovery-in-progress-p)))
        (call-with-settled-primary-snapshot #'capture)
        (capture))))

(defun begin-statement-snapshot (backend curcid registration)
  (flet ((capture () (make-snapshot curcid :register registration)))
    (declare (dynamic-extent #'capture))
    (let ((snapshot (wait-for-xid-wraparound backend #'capture)))
      (wal-test-pause-once :after-statement-snapshot)
      snapshot)))
