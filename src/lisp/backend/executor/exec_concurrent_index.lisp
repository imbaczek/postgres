;;;; exec_concurrent_index.lisp -- Concurrent index creation and removal.

(in-package #:pg)

(defun concurrent-drop-target (table name original if-exists)
  (let ((current (refresh-index-ddl-target name original if-exists)))
    (when current (ensure-current-table table))
    current))

(defun call-with-concurrent-index-phase (function)
  "Finish one durable phase without retaining transaction resources in the wait."
  (let ((*catalog-save-error-after-durable-p* nil))
    (sb-sys:without-interrupts
      (unwind-protect
           (progn
             (set-backend-state *backend* :in-progress)
             (sb-sys:with-local-interrupts
               (call-with-prepared-final-ddl
                (lambda ()
                  (funcall function)
                  (commit-transaction)))))
        (when (eq (backend-state *backend*) :in-progress)
          (abort-transaction))))))

(defun write-concurrent-index-state (database old new &optional logical-ast routine-bindings)
  "Replace the catalog object so admitted writers keep their original index state."
  (validate-index-build-routine-bindings routine-bindings #'sql-stored-routine-by-oid)
  (when logical-ast
    (validate-index-build-logical-capture routine-bindings database))
  (let* ((indexes (database-indexes database))
         (name (pg-index-name old)))
    (unless (eq old (gethash name indexes))
      (error "concurrent index phase lost catalog ownership"))
    (when (and (pg-index-logical-visible-p old) (not (pg-index-logical-visible-p new)))
      (check-stored-regclass-drop-dependencies database (list old))
      (check-no-dependent-view old (database-tables database)))
    (call-with-catalog-durability-rollback-under-lock
     (lambda () (setf (gethash name indexes) old))
     (lambda ()
       (setf (gethash name indexes) new)
       (save-catalog :final-ddl-p t :applied-logical-event-id nil
                     :logical-event (when logical-ast
                                      (logical-catalog-event-for-ast logical-ast)))))))

(defun concurrent-index-identity-changes-p (table old new)
  (with-write-lock
    (let* ((indexes (table-indexes table))
           (before (logical-table-replica-identity table indexes))
           (after (logical-table-replica-identity table (substitute new old indexes :test #'eq))))
      (not (equal (sort before #'<) (sort after #'<))))))

(defun publish-concurrent-index-state (database table old new logical-ast &optional routine-bindings)
  "Keep old logical row keys ordered before the catalog event that changes them.
When the identity changes, block new writers and drain those admitted under the
old identity before publishing the event and replacement catalog object."
  (call-with-concurrent-index-phase
   (lambda ()
     (if logical-ast
         (with-schema-write-lock
           (flet ((publish ()
                    (with-logical-ddl-publication (logical-ast)
                      (write-concurrent-index-state database old new logical-ast routine-bindings))))
             (if (concurrent-index-identity-changes-p table old new)
                 (call-with-concurrent-index-writer-fence (pg-class-relfilenode table) #'publish)
                 (publish))))
         (with-write-catalog-locks
           (write-concurrent-index-state database old new nil routine-bindings))))))

(defun set-concurrent-drop-state (database table index &key dead)
  (let* ((new (copy-pg-index index))
         (logical-ast (when (pg-index-logical-visible-p index)
                        (list :type :drop-index :names (list (pg-index-name index))))))
    (setf (pg-index-valid-p new) nil
          (pg-index-logical-visible-p new) nil)
    (when dead
      (setf (pg-index-ready-p new) nil
            (pg-index-live-p new) nil))
    (publish-concurrent-index-state database table index new logical-ast)
    new))

(defun run-concurrent-index-drop (database table index)
  ;; First stop new scans, then drain users before marking the index dead.
  ;; Drain users of the old state again before removing its catalog and storage.
  (let ((node (pg-class-relfilenode table)))
    (when (or (pg-index-valid-p index) (pg-index-logical-visible-p index))
      (setf index (set-concurrent-drop-state database table index)))
    (when (pg-index-live-p index)
      (wal-test-pause :after-concurrent-index-invalid)
      (wait-for-concurrent-index-users node :readers t)
      (setf index (set-concurrent-drop-state database table index :dead t)))
    (wal-test-pause :after-concurrent-index-dead)
    (wait-for-concurrent-index-users node :readers t)
    (call-with-concurrent-index-phase
     (lambda ()
       (with-write-catalog-locks
         (ensure-current-table table)
         (unless (eq index (lookup-index (pg-index-name index)))
           (error "concurrent index drop lost catalog ownership"))
         (check-stored-regclass-drop-dependencies database (list index))
         (check-no-dependent-view index (database-tables database))
         (with-catalog-mutation-rollback (database)
           (drop-index* database (pg-index-name index))
           (save-catalog :final-ddl-p t :applied-logical-event-id nil)))))))

(defun exec-drop-index-concurrently (stream ast)
  (let* ((name (first (getf ast :names)))
         (if-exists (getf ast :if-exists))
         (database (current-database))
         (index nil)
         (table nil)
         (removed nil))
    (with-write-lock
      (setf index (lookup-index name)
            table (and index (find-table-by-oid (pg-index-table-oid index))))
      (when (and (null index) (relation-name-in-use-p database name))
        (ereport "42809" "\"~a\" is not an index" name)))
    (when (partition-index-p index)
      (ereport "0A000" "cannot concurrently drop a partition hierarchy index"))
    (when (and index (null table))
      (error "index has no owning table"))
    (when table
      (with-relation-maintenance-locks
          ((list (pg-class-relfilenode table) (pg-index-relfilenode index)) :kind :concurrent-index)
        (let ((target (with-write-lock
                        (concurrent-drop-target table name index if-exists))))
          (when target
            (when (pg-index-constraint-p target)
              (ereport "2BP01"
                       "cannot drop index \"~a\" because constraint \"~a\" on table \"~a\" requires it"
                       name name (pg-class-name table)))
            (run-concurrent-index-drop database table target)
            (setf removed t)))))
    (unless removed
      (unless if-exists (ereport "42704" "index \"~a\" does not exist" name))
      (send-notice stream (format nil "index \"~a\" does not exist, skipping" name)))
    (send-command-complete stream "DROP INDEX")))

(defun concurrent-index-name-available-p (database name if-not-exists)
  (or (not (relation-name-in-use-p database name))
      (and (not if-not-exists)
           (ereport "42P07" "relation \"~a\" already exists" name))))

(defun reserve-concurrent-index (database table ast)
  (with-write-catalog-locks
    (ensure-current-table table)
    (let* ((name (getf ast :name))
           (advanced-p (expression-index-definition-p ast))
           (columns (unless advanced-p (resolve-attnums table (getf ast :columns)))))
      (unless advanced-p
        (check-index-definition table columns))
      (when (concurrent-index-name-available-p database name (getf ast :if-not-exists))
        (let ((index (allocate-index-definition table ast columns)))
          (setf (pg-index-ready-p index) nil
                (pg-index-logical-visible-p index) nil)
          (values index (index-build-routine-bindings index)))))))

(defun publish-concurrent-index-definition (database table index if-not-exists routine-bindings)
  (let ((published nil))
    (call-with-concurrent-index-phase
     (lambda ()
       (with-write-catalog-locks
         (ensure-current-table table)
         (validate-index-build-routine-bindings routine-bindings #'sql-stored-routine-by-oid)
         (let ((name (pg-index-name index))
               (old-indexes (pg-class-indexes table)))
           (when (concurrent-index-name-available-p database name if-not-exists)
             (call-with-catalog-durability-rollback-under-lock
              (lambda ()
                (remhash name (database-indexes database))
                (setf (pg-class-indexes table) old-indexes))
              (lambda ()
                (publish-index* database index table)
                (save-catalog :final-ddl-p t :applied-logical-event-id nil)
                (setf published t))))))))
    published))

(defun cleanup-unpublished-concurrent-index (database index)
  "Discard reserved storage if no durable catalog phase owns it."
  (unless *wal-poisoned*
    (with-write-catalog-locks
      (unless (eq index (gethash (pg-index-name index) (database-indexes database)))
        (wal-defer-relation-delete (pg-index-relfilenode index))
        (save-catalog :applied-logical-event-id nil)))))

(defun install-concurrent-index-definition (database table index ast routine-bindings)
  (let ((published nil))
    (unwind-protect
         (progn
           (btree-init (pg-index-relfilenode index))
           (setf published
                 (publish-concurrent-index-definition
                  database table index (getf ast :if-not-exists) routine-bindings)))
      (unless published
        (cleanup-unpublished-concurrent-index database index)))))

(defun set-concurrent-create-state (database table index routine-bindings &optional logical-ast)
  (let ((new (copy-pg-index index)))
    (setf (pg-index-ready-p new) t)
    (when logical-ast
      (setf (pg-index-valid-p new) t
            (pg-index-logical-visible-p new) t))
    (publish-concurrent-index-state database table index new logical-ast routine-bindings)
    new))

(defun run-concurrent-index-create (database table index ast routine-bindings)
  ;; Wait out writers that did not see the definition, build, then make writers
  ;; maintain the index.  After those using the unready state have finished,
  ;; validate against a fresh snapshot and drain older snapshots before making
  ;; the index valid.  Each published state survives a later phase failure.
  (let ((heap (pg-class-relfilenode table))
        (logical-ast (copy-list ast))
        (safe-p (not (expression-index-definition-p ast)))
        (*wal-row-page-write-p* nil))
    (remf logical-ast :concurrently)
    (wal-test-pause :after-concurrent-index-unready)
    (wait-for-concurrent-index-users heap)
    (let ((built-snapshot
            (with-statement-snapshot (snapshot (lambda (registration)
                                                 (capture-concurrent-index-snapshot registration safe-p)))
              (build-concurrent-index index table snapshot)
              snapshot)))
      (wal-test-pause :after-concurrent-index-build)
      (setf index (set-concurrent-create-state database table index routine-bindings))
      (wal-test-pause :after-concurrent-index-ready)
      (wait-for-concurrent-index-users heap)
      (let ((reference
              (with-statement-snapshot (snapshot (lambda (registration)
                                                   (capture-concurrent-index-snapshot registration safe-p)))
                (wal-test-pause :before-concurrent-index-validation)
                (validate-concurrent-index index table snapshot built-snapshot)
                snapshot)))
        (wal-test-pause :after-concurrent-index-validation)
        (wait-for-concurrent-index-snapshots reference)))
    (set-concurrent-create-state database table index routine-bindings logical-ast)))

(defun exec-create-index-concurrently (stream ast)
  (check-index-storage-method ast)
  (let* ((database (current-database))
         (table (with-write-lock (resolve-table-or-error (getf ast :table))))
         (built nil))
    (check-index-key-count (append (or (getf ast :index-keys) (getf ast :columns)) (getf ast :include)))
    (with-relation-maintenance-locks ((list (pg-class-relfilenode table)) :kind :concurrent-index)
      (multiple-value-bind (index routine-bindings) (reserve-concurrent-index database table ast)
        (when (and index (install-concurrent-index-definition database table index ast routine-bindings))
          (run-concurrent-index-create database table index ast routine-bindings)
          (setf built t))))
    (unless built
      (send-notice stream
                   (format nil "relation \"~a\" already exists, skipping" (getf ast :name))
                   "NOTICE" "42P07"))
    (send-command-complete stream "CREATE INDEX")))

(defun exec-alter-index (stream ast)
  (let* ((name (getf ast :name))
         (new-name (getf ast :new-name))
         (db nil)
         (idx nil)
         (table nil))
    (with-write-lock
      (setf db (current-database)
            idx (lookup-index name)
            table (when idx (find-table-by-oid (pg-index-table-oid idx)))))
    (unless idx
      (ereport "42704" "index \"~a\" does not exist" name))
    (unless table
      (ereport "42P01" "table for index \"~a\" does not exist" name))
    (when (partition-index-p idx)
      (invoke-restart 'stage-partition-ddl idx))
    (with-table-ddl (table :ast ast :indexes (list idx) :wait-readers t)
      (let ((current (refresh-index-ddl-target name idx)))
        (with-catalog-mutation-rollback (db)
          (rename-index* db name new-name)
          (save-catalog :final-ddl-p t :logical-event
                        (logical-index-ddl-event (when (pg-index-logical-visible-p current) ast))))))
    (send-command-complete stream "ALTER INDEX")))
