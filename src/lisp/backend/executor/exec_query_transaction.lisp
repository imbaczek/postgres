;;;; Start query transactions, roll back savepoints and protect final DDL cleanup.

(in-package #:pg)

(defun begin-query-transaction (&key (implicit-query-block-p t)
                                  (isolation-level :read-committed)
                                  (read-only (backend-transaction-read-only-p *backend*)))
  "Start a transaction owned by the current query or procedural segment."
  (with-catalog-read-lock (synchronize-relation-name-cache-generation))
  (sb-sys:without-interrupts
    (clear-backend-command-id-used *backend*)
    (setf (backend-isolation-level *backend*) isolation-level
          (backend-read-only *backend*) read-only
          (backend-settings-transaction-start *backend*) nil
          (backend-implicit-query-block *backend*) implicit-query-block-p
          (backend-command-id *backend*) 0)
    (set-backend-state *backend* :in-progress)))

(defun rollback-backend-savepoint (backend checkpoint)
  "Restore the heap, catalog, logical stream, locks and portals to CHECKPOINT."
  (handler-case
      (progn
        (abort-savepoint-attempts backend checkpoint)
        (restore-savepoint-portals (backend-savepoint-portal-checkpoint checkpoint))
        (undo-heap-to-savepoint (backend-savepoint-heap-checkpoint checkpoint))
        (restore-catalog-savepoint backend (backend-savepoint-catalog-checkpoint checkpoint))
        (setf (backend-role-changes backend)
              (copy-tree (backend-savepoint-role-changes checkpoint)))
        (restore-maintenance-savepoint backend (backend-savepoint-maintenance-checkpoint checkpoint))
        (restore-backend-savepoint-logical-state backend checkpoint)
        (release-on-conflict-row-locks
         (backend-xid backend) (backend-savepoint-conflict-row-checkpoint checkpoint))
        (restore-foreign-key-savepoint-state backend (backend-savepoint-foreign-key-state checkpoint))
        (restore-savepoint-relation-access backend (backend-savepoint-relation-access-checkpoint checkpoint))
        (session-restore-savepoint-settings backend (backend-savepoint-session-setting-bindings checkpoint))
        (set-backend-state backend :in-progress))
    (error (condition)
      (unless (fatal-error-p condition) (abort-transaction))
      (error condition))))

(defun call-with-prepared-final-ddl (function)
  "Protect cleanup after durable final DDL publication on every exit."
  (prepare-backend-final-ddl *backend*)
  (let ((context (backend-wal-obligation *backend*))
        (complete nil))
    (sb-sys:without-interrupts
      (unwind-protect
           (multiple-value-prog1
               (sb-sys:allow-with-interrupts
                 (sb-sys:with-local-interrupts (funcall function)))
             (setf complete t))
        (when (and (not complete) (transaction-wal-obligation-final-ddl-p context))
          (finish-failed-final-ddl *backend*))))))
