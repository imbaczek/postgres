;;;; Child identities for savepoints and PL/pgSQL exception blocks.
(in-package #:pg)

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

(defun wal-publish-abort (xid &optional parent)
  "Serialize abort and CLOG with accepted commits. Never overwrite a commit
on an error path that ran after asynchronous acceptance."
  (when (and *wal-ready* (not *wal-poisoned*))
    (with-wal-publication-fence (begin-publication)
      (wal-settle-page-publications-under-lock)
      (clog-require-no-pending-commits)
      (when (clog-outcome-pending-p xid)
        (let* ((timestamp (postgres-current-timestamp))
               (payload (wal-encode-abort xid (or parent 0) timestamp)))
          (begin-publication)
          (wal-append-batch-start)
          (wal-append-record +wal-record-abort+ xid payload)
          (wal-note-outcome-under-lock timestamp)
          (wal-flush)
          (clog-set xid +clog-aborted+ :fsync t))))))

(defun abort-savepoint-attempts (backend &optional through)
  "Finish active children through the named checkpoint, innermost first.
An error can already have aborted the current attempt. ROLLBACK TO
reuses the checkpoint but acquires a fresh identity on its next write."
  (sb-sys:without-interrupts
    (dolist (checkpoint (backend-savepoints backend))
      (let ((xid (backend-savepoint-outcome-xid checkpoint)))
        (when xid
          (wal-publish-abort xid (backend-savepoint-parent-xid checkpoint))
          (setf (backend-savepoint-outcome-xid checkpoint) nil
                (backend-savepoint-parent-xid checkpoint) nil)))
      (when (eq checkpoint through) (return)))))
