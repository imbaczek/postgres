;;;; Checkpoint savepoints and record child outcomes for rollback and PL/pgSQL errors.
(in-package #:pg)

(defstruct foreign-key-savepoint-state
  (checks nil :read-only t)
  (modes nil :read-only t)
  (grants nil :read-only t))

(defun capture-savepoint-relation-access (backend)
  (let ((owner (relation-lock-owner-xid (backend-xid backend) backend)))
    (flet ((owned-relations (table)
             (loop for node being the hash-keys in table using (hash-value owners)
                   when (member owner owners :test #'=) collect node)))
      (multiple-value-bind (readers writers)
          (when owner
            (with-relation-registry ()
              (values (owned-relations *relation-readers*)
                      (owned-relations *relation-writers*))))
        (list readers writers (backend-virtual-relation-reads backend)
              (backend-transaction-relation-gates backend))))))

(defun restore-savepoint-relation-access (backend checkpoint)
  (setf (backend-virtual-relation-reads backend) (third checkpoint))
  (let ((owner (relation-lock-owner-xid (backend-xid backend) backend)))
    (when owner
      (with-relation-registry ()
        (loop for table in (list *relation-readers* *relation-writers*)
              for keep in (list (first checkpoint) (second checkpoint))
              do (maphash (lambda (node owners)
                            (when (and (member owner owners :test #'=)
                                       (not (member node keep :test #'=)))
                              (let ((remaining (remove owner owners :test #'=)))
                                (if remaining
                                    (setf (gethash node table) remaining)
                                    (remhash node table)))))
                          table))
        (notify-relation-waiters))))
  ;; Keep admission closed until the rolled-back registrations are gone.
  (release-transaction-relation-locks backend (fourth checkpoint)))

(defun capture-foreign-key-savepoint-state (backend)
  "Capture pending checks, timing overrides and referenced-key grants."
  (let* ((xid (backend-xid backend))
         (checks (backend-deferred-foreign-key-checks backend))
         (modes (backend-foreign-key-constraint-modes backend))
         (grants (when xid (referenced-key-grant-checkpoint xid))))
    (if (or checks modes grants)
        (make-foreign-key-savepoint-state :checks checks :modes modes :grants grants)
        ;; Restore still clears state acquired after this empty checkpoint.
        (load-time-value (make-foreign-key-savepoint-state) t))))

(defun restore-foreign-key-savepoint-state (backend state)
  "Restore foreign-key state after the owning subtransaction's writes are undone."
  (sb-sys:without-interrupts
    (setf (backend-deferred-foreign-key-checks backend) (foreign-key-savepoint-state-checks state)
          (backend-foreign-key-constraint-modes backend) (foreign-key-savepoint-state-modes state))
    (when (backend-xid backend)
      (restore-referenced-key-grants (backend-xid backend) (foreign-key-savepoint-state-grants state))))
  (values))

(defun capture-backend-savepoint (backend name &optional (checkpoint (make-backend-savepoint)))
  "Fill CHECKPOINT with the backend state needed to roll back a savepoint."
  (setf (backend-savepoint-name checkpoint) name
        (backend-savepoint-catalog-checkpoint checkpoint)
        (capture-catalog-savepoint (backend-catalog-transaction backend))
        (backend-savepoint-role-changes checkpoint) (copy-tree (backend-role-changes backend))
        (backend-savepoint-session-setting-bindings checkpoint) :deferred
        (backend-savepoint-portal-checkpoint checkpoint)
        (capture-savepoint-portals)
        (backend-savepoint-relation-access-checkpoint checkpoint) (capture-savepoint-relation-access backend)
        (backend-savepoint-heap-checkpoint checkpoint) (backend-heap-undo-log backend)
        (backend-savepoint-maintenance-checkpoint checkpoint) (backend-maintenance-changes backend)
        (backend-savepoint-foreign-key-state checkpoint) (capture-foreign-key-savepoint-state backend)
        (backend-savepoint-conflict-row-checkpoint checkpoint) (on-conflict-row-lock-checkpoint (backend-xid backend))
        (backend-savepoint-logical-checkpoint checkpoint)
        (capture-logical-spool-checkpoint (backend-logical-spool backend))
        (backend-savepoint-logical-bytes checkpoint) (backend-logical-change-bytes backend)
        (backend-savepoint-binary-required-database checkpoint)
        (sb-thread:with-mutex (*xid-lock*)
          (gethash (backend-xid backend) *logical-binary-required-xids*)))
  checkpoint)

(defun restore-backend-savepoint-logical-state (backend savepoint)
  (setf (backend-logical-spool backend)
        (restore-logical-spool-checkpoint (backend-logical-spool backend)
                                          (backend-savepoint-logical-checkpoint savepoint))
        (backend-logical-change-bytes backend)
        (backend-savepoint-logical-bytes savepoint))
  (let ((xid (backend-xid backend))
        (database (backend-savepoint-binary-required-database savepoint)))
    (when xid
      (sb-thread:with-mutex (*xid-lock*)
        (if database
            (setf (gethash xid *logical-binary-required-xids*) database)
            (remhash xid *logical-binary-required-xids*)))))
  (values))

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
