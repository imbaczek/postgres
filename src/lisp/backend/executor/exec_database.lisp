;;;; Cluster-level database commands. See commands/dbcommands.c.

(in-package #:pg)

(defun database-ddl-p (ast)
  (member (getf ast :type) '(:create-database :drop-database)))

(defun database-command-tag (ast)
  (ecase (getf ast :type)
    (:create-database "CREATE DATABASE")
    (:drop-database "DROP DATABASE")))

(defun check-database-ddl-admission (ast multi-statement-p)
  "Match utility.c's read-only check followed by PreventInTransactionBlock.
A logical subscriber applies changes within one database, never to the cluster."
  (when *logical-event-apply-id*
    (ereport "08P01" "unexpected database command in a logical event"))
  (when (backend-transaction-read-only-p)
    (ereport "25006" "cannot execute ~a in a read-only transaction" (database-command-tag ast)))
  (when (or multi-statement-p (not (eq (backend-state *backend*) :idle)))
    (ereport "25001" "~a cannot run inside a transaction block" (database-command-tag ast))))

(defun check-database-encoding (value template)
  (let ((id (if (integerp value) value (sql-encoding-id value))))
    (unless (<= 0 id (1- (length +sql-encoding-names+)))
      (ereport "42704" "~s is not a valid encoding name" value))
    (unless (= id 6)
      (unless (equal template "template0")
        (ereport "22023" "new encoding does not match encoding of the template database"))
      (ereport "0A000" "only UTF8 databases are supported"))))

(defun check-database-option (key value kind template)
  "Honor explicit requests for supported settings. Do not silently substitute
defaults for an unavailable owner, locale, encoding or storage policy."
  (flet ((unsupported ()
           (ereport "0A000" "unsupported value for CREATE DATABASE option ~s" key)))
    (cond
      ((eq kind :default))
      ((string= key "owner")
       (let ((role (catalog-role-by-name (princ-to-string value) (sql-visible-roles *catalog* nil))))
         (unless (= (pg-role-oid role) +bootstrap-role-oid+) (unsupported))))
      ((string= key "encoding") (check-database-encoding value template))
      ((string= key "tablespace")
       (unless (equal value "pg_default")
         (when (equal value "pg_global")
           (ereport "22023" "pg_global cannot be used as default tablespace"))
         (ereport "42704" "tablespace ~s does not exist" value)))
      ((member key '("locale" "lc_collate" "lc_ctype") :test #'string=)
       (unless (equal value "C") (unsupported)))
      ((string= key "connection_limit")
       (unless (eq kind :integer) (ereport "42601" "connection limit requires an integer value"))
       (when (< value -1) (ereport "22023" "invalid connection limit: ~d" value))
       (unless (= value -1) (unsupported)))
      ((member key '("is_template" "allow_connections") :test #'string=)
       (multiple-value-bind (property enabled diagnostic) (decode-utility-boolean key key value kind)
         (declare (ignore property))
         (when diagnostic (apply #'ereport diagnostic))
         (unless (eq enabled (string= key "allow_connections")) (unsupported))))
      (t (unsupported)))))

(defun database-creation-template (options)
  ;; gram.y keeps declarations in order. Even invalid combinations reach
  ;; Execute, after the transaction and read-only checks in utility.c.
  (loop with seen = nil for (key) in options
        do (unless (member key '("owner" "template" "encoding" "tablespace" "is_template"
                                 "allow_connections" "connection_limit" "locale" "lc_collate"
                                 "lc_ctype" "locale_provider" "builtin_locale" "icu_locale"
                                 "icu_rules" "collation_version" "strategy") :test #'string=)
             (ereport "42601" "option ~s not recognized" key))
           (when (member key seen :test #'string=)
             (ereport "42601" "conflicting or redundant options"))
           (push key seen))
  (let ((name (or (second (assoc "template" options :test #'string=)) "template1")))
    (loop for (key value kind) in options unless (string= key "template")
          do (check-database-option key value kind name))
    (get-database (princ-to-string name))))

(defun check-database-users (database)
  "STARTUP-DATABASE sets the OID under the catalog lock after registration.
An unassigned backend must do its lookup after we release that same lock.
Compare OIDs so a dropped and recreated database cannot be mistaken for the
one a backend entered."
  (let ((oid (database-oid database)))
    (when (or (plusp (database-maintenance-users database))
              (loop for backend in (list-backends)
                      thereis (and (not (eq backend *backend*)) (eql oid (backend-database-oid backend)))))
      (ereport "55006" "database ~s is being accessed by other users" (database-name database)))))

(defun check-database-drop (database)
  (let ((oid (database-oid database)) (name (database-name database)))
    (when (database-template-p database)
      (ereport "42809" "cannot drop a template database"))
    (when (eql oid (database-oid (current-database)))
      (ereport "55006" "cannot drop the currently open database"))
    ;; Native base backup validation and offline adoption require postgres.
    (when (string= name "postgres")
      (ereport "0A000" "the administrative database is required for physical recovery"))
    (check-database-users database)
    ;; Stopped subscribers still own remote slots. Their state lives in
    ;; private relations, not pg_subscription. Require explicit teardown.
    (dolist (table +logical-private-schema-table-names+)
      (when (gethash table (database-tables database))
        (ereport "55006" "database ~s contains subscription state" name
                 :hint "Retire the source slots and remove the subscription state tables first.")))
    (sb-thread:with-mutex (*wal-lock*)
      (when (or (loop for slot being the hash-values of *wal-replication-slots*
                        thereis (eql oid (wal-replication-slot-database-oid slot)))
                (loop for dbid being the hash-values of *wal-logical-catalog-event-interests*
                        thereis (eql oid dbid)))
        (ereport "55006" "database ~s is used by logical replication" name)))))

(defun install-database-change (name old)
  "Replace the name map without mutating it under readers of other databases.
A database has no private directory here. WAL carries its exact storage list
beside the new catalog, just as it does for a transactional table drop."
  (let* ((databases (catalog-databases *catalog*))
         (next (catalog-next-oid *catalog*))
         (updated (make-hash-table :test #'equal :size (1+ (hash-table-count databases))))
         (deletes (and old (database-storage-nodes old))))
    (maphash (lambda (key db) (unless (equal key name) (setf (gethash key updated) db))) databases)
    (call-with-catalog-durability-rollback-under-lock
     (lambda ()
       (setf (catalog-next-oid *catalog*) next (catalog-databases *catalog*) databases))
     (lambda ()
       (unless old
         (setf (gethash name updated) (make-database :name name :oid (allocate-oid))))
       (setf (catalog-databases *catalog*) updated)
       (when deletes
         (let ((retained (catalog-physical-relfilenode-set *catalog*)))
           (when (some (lambda (node) (gethash node retained)) deletes)
             (ereport "XX001" "database ~s shares storage with another database" name))))
       (wal-test-pause :before-database-catalog-save)
       (save-catalog :final-ddl-p t :deferred-relations deletes :applied-logical-event-id nil)
       (or old (gethash name updated))))))

(defun publish-database-change (ast)
  "Check every user of the target under the same locks as startup and save.
Only the bootstrap user can administer the shared pg_database catalog."
  (unless (equal (current-user-name) "postgres")
    (ereport "42501" "permission denied for ~a" (database-command-tag ast)))
  (with-write-catalog-locks
    (let* ((name (getf ast :name))
           (old (gethash name (catalog-databases *catalog*))))
      (ecase (getf ast :type)
        (:create-database
         (when (or (find #\Newline name) (find #\Return name))
           (ereport "22023" "database name ~s contains a newline or carriage return character" name))
         (let ((source (database-creation-template (getf ast :options))))
           (when old (ereport "42P04" "database ~s already exists" name))
           (check-database-users source)
           (unless (database-empty-p source)
             (ereport "0A000" "copying a nonempty database is not supported"))))
        (:drop-database
         (unless old
           (when (getf ast :if-exists) (return-from publish-database-change nil))
           (ereport "3D000" "database ~s does not exist" name))
         (check-database-drop old)))
      (install-database-change name old))))

(defun exec-database-ddl (stream ast)
  (unless (publish-database-change ast)
    (send-notice stream (format nil "database ~s does not exist, skipping" (getf ast :name))
                 "NOTICE" "00000"))
  (send-command-complete stream (database-command-tag ast)))
