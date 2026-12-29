;;;; exec_catalog_stage.lisp -- Staged catalog DDL, foreign keys, and views.

(in-package #:pg)

(defun foreign-key-rename-ddl-p (ast)
  (and (eq (getf ast :type) :alter-table)
       (eq (getf ast :action) :rename-constraint)
       (null (getf ast :actions))
       (with-write-lock
         (let ((table (lookup-sql-user-relation (getf ast :table))))
           (when table
             (find (getf ast :constraint-name) (pg-class-foreign-keys table)
                   :key #'pg-foreign-key-name :test #'string=))))))

(defun staged-table-alteration-p (ast &optional (include-defaults-p t))
  (and (eq :alter-table (getf ast :type))
       (flet ((supported-action-p (action)
                (let ((kind (getf action :action)))
                  (or (member kind '(:add-column :drop-column :rename-column :set-not-null
                                     :drop-not-null :alter-column-type :set-autovacuum-options
                                     :reset-autovacuum-options))
                      (and include-defaults-p (member kind '(:set-default :drop-default)))))))
         (or (supported-action-p ast)
             (some #'supported-action-p (getf ast :actions))
             (foreign-key-rename-ddl-p ast)
             (and (null (getf ast :actions))
                  (member (getf ast :action) '(:rename-constraint :drop-constraint))
                  (with-write-lock
                    (let ((table (lookup-sql-relation (getf ast :table))))
                      (and table
                           (find-not-null-constraint-column table
                                                            (getf ast :constraint-name))))))))))

(defun foreign-key-create-ddl-p (ast)
  (and (eq (getf ast :type) :create-table)
       (find :foreign-key (getf ast :constraints) :key (lambda (constraint) (getf constraint :kind)))))

(defun foreign-key-add-ddl-p (ast)
  (and (eq (getf ast :type) :alter-table)
       (eq (getf ast :action) :add-foreign-key)))

(defun foreign-key-validation-ddl-p (ast)
  (and (eq (getf ast :type) :alter-table)
       (eq (getf ast :action) :validate-constraint)
       (with-write-lock
         (let ((table (lookup-sql-user-relation (getf ast :table))))
           (and table
                (find (getf ast :constraint-name) (pg-class-foreign-keys table)
                      :key #'pg-foreign-key-name :test #'string=))))))

(defun stageable-catalog-ddl-p (ast &optional (partition-p (partition-catalog-ddl-p ast)))
  (or partition-p
      (and (eq :drop-sequence (getf ast :type)) (getf ast :cascade))
      (staged-table-alteration-p ast)
      (foreign-key-add-ddl-p ast)
      (foreign-key-validation-ddl-p ast)
      (and (member (getf ast :type) '(:create-table :drop-table :create-view :drop-view :create-index :drop-index
                                      :create-function :alter-function :drop-function :comment-function :language-acl))
           (not (getf ast :concurrently)))))

(defun partition-constraint-ddl-p (ast)
  (member (getf ast :action) '(:add-primary-key :add-unique :drop-constraint :rename-constraint)))

(defun partition-catalog-ddl-p (ast)
  "Use the transactional catalog for partition DDL even in autocommit.
The executor rechecks the affected objects under their relation gates."
  (flet ((partition-p (name)
           (let ((table (lookup-sql-relation name)))
             (and (pg-class-p table) (partition-table-p table)))))
    (and (not (getf ast :concurrently))
         (case (getf ast :type)
           (:alter-table
            (or (member (getf ast :action) '(:rename-table :attach-partition :detach-partition))
                (and (partition-constraint-ddl-p ast)
                     (with-write-lock (partition-p (getf ast :table))))))
           (:alter-index (with-write-lock (partition-index-p (lookup-index (getf ast :name)))))
           (:create-table (or (getf ast :partition-key) (getf ast :partition-of)))
           (:create-index (with-write-lock (partition-p (getf ast :table))))
           (:drop-table (with-write-lock (some #'partition-p (getf ast :names))))
           (:drop-index
            (with-write-lock
              (some (lambda (name) (partition-index-p (lookup-index name))) (getf ast :names))))))))

(defun catalog-ddl-mode (ast)
  "Classify once for both statement admission and execution."
  (cond ((partition-catalog-ddl-p ast) :partition)
        ((and (stageable-catalog-ddl-p ast nil)
              (or (member (getf ast :type) '(:create-view :drop-view :create-function :alter-function :drop-function
                                             :comment-function :language-acl))
                  (and (member (getf ast :type) '(:drop-table :drop-index :drop-sequence)) (getf ast :cascade))
                  (staged-table-alteration-p ast nil)
                  (foreign-key-create-ddl-p ast)
                  (foreign-key-add-ddl-p ast)
                  (foreign-key-validation-ddl-p ast)
                  (backend-explicit *backend*)
                  (backend-implicit-query-block *backend*)))
         :staged)))

(defun append-staged-transaction-ddl (transaction ast)
  "Append a cooked operation beside the surrounding row changes."
  (let* ((database-oid (database-oid (catalog-transaction-database transaction)))
         (change (make-logical-change
                  :kind :transaction-ddl :database-oid database-oid
                  :event-payload
                  (catalog-readable-data-string
                   (list :version 1 :database-oid database-oid :ast ast)))))
    (logical-capture-change *backend* change +max-logical-transaction-bytes+)
    (setf (catalog-transaction-logical-ddl-p transaction) t)))

(defmacro capture-staged-transaction-ddl ((transaction) &body cooked-ast)
  "Build the replay AST only when this XID captures logical changes. In particular,
avoid acquiring the catalog read lock or allocating a thunk on the local-only path."
  (let ((owner (gensym "TRANSACTION-")))
    `(let ((,owner ,transaction))
       (when (and (catalog-transaction-capture-ddl-p ,owner)
                  (logical-note-xid-mutation-needs-capture-p (backend-xid *backend*)))
         (append-staged-transaction-ddl ,owner (progn ,@cooked-ast))))))

(defun begin-catalog-ddl ()
  "Retain schema admission and create the transaction-private catalog on demand."
  (when (or *logical-event-schema-contract* *logical-event-apply-id*)
    (ereport "0A000" "transactional DDL cannot yet apply a logical catalog event"))
  (when (backend-final-ddl-committed-p *backend*)
    (ereport "0A000" "transactional DDL cannot follow separately published catalog changes"))
  (unless *wal-ready*
    (ereport "0A000" "transactional catalog changes require native WAL"))
  (get-current-xid)
  (release-backend-transaction-schema-lease *backend*)
  (acquire-transaction-schema-write-lock *backend*)
  (with-write-catalog-locks
    (or (backend-catalog-transaction *backend*)
        (setf (backend-catalog-transaction *backend*) (make-catalog-transaction (current-database))))))

(defun admit-staged-catalog-change (transaction)
  "Check slot admission under the catalog locks before an effective change.
The first change chooses the capture mode. Earlier no-ops leave it undecided."
  (let* ((database (catalog-transaction-database transaction))
         (mode (sb-thread:with-mutex (*wal-lock*)
                 (wal-transactional-ddl-mode-under-lock (database-oid database))))
         (capture-p (if (catalog-transaction-staged-ddl-p transaction)
                        (catalog-transaction-capture-ddl-p transaction)
                        (and (eq mode :transactional)
                             (logical-capture-xid-needed-p (backend-xid *backend*))))))
    (when (and mode (or (eq mode :incompatible) (not capture-p)))
      (ereport "0A000" "transactional DDL requires compatible logical replication slots"))
    (setf (catalog-transaction-capture-ddl-p transaction) capture-p)))

(defun language-acl-grant-option-p (items role &optional memberships)
  "Check direct USAGE grant options, including inherited options when supplied."
  (let ((usage (sql-acl-rights-mask "U")))
    (flet ((holds-role-p (target)
             (or (eql role target)
                 (and memberships (sql-role-membership-p role target :usage memberships)))))
      (or (holds-role-p +bootstrap-role-oid+)
          (some (lambda (item)
                  (and (logtest usage (sql-aclitem-grant-options item))
                       (holds-role-p (sql-aclitem-grantee item))))
                items)))))

(defun revoke-dependent-language-grants (items grantee cascade-p memberships)
  "Remove grants issued by a role that lost its last inherited USAGE grant option.
An alternate inherited option keeps the role's outgoing grants valid."
  (let ((usage (sql-acl-rights-mask "U")))
    (labels ((prune (role)
               (unless (language-acl-grant-option-p items role memberships)
                 (loop for item = (find role items :key #'sql-aclitem-grantor)
                       while item
                       do (unless cascade-p
                            (error 'pg-error :sqlstate "2BP01"
                                             :message "dependent privileges exist"
                                             :hint "Use CASCADE to revoke them too."))
                          (setf items (remove item items :test #'eq :count 1))
                          (when (logtest usage (sql-aclitem-grant-options item))
                            (prune (sql-aclitem-grantee item)))))))
      (prune grantee)
      items)))

(defun check-language-grant-option-cycle (items grantee grantor memberships)
  "Require the grantor's grant option to survive revocation from the recipient."
  (unless (eql grantor +bootstrap-role-oid+)
    (let* ((without-options
               (remove-if (lambda (item)
                            (and (eql grantee (sql-aclitem-grantee item))
                                 (logtest (sql-acl-rights-mask "U")
                                          (sql-aclitem-grant-options item))))
                          items))
           (independent (revoke-dependent-language-grants without-options grantee t memberships)))
      (unless (language-acl-grant-option-p independent grantor memberships)
        (ereport "0LP01" "grant options cannot be granted back to your own grantor")))))

(defun merge-language-acl (acl grantees revoke-p grant-option-p &key cascade-p (grantor +bootstrap-role-oid+))
  "Apply USAGE grants in existing ACL order, enforcing dependent revocation."
  (let ((items (coerce (sql-array-elements acl) 'list))
        (usage (sql-acl-rights-mask "U")))
    (dolist (grantee grantees)
      (when (and (not revoke-p) grant-option-p)
        (check-language-grant-option-cycle items grantee grantor (sql-role-memberships)))
      (let* ((position (position-if (lambda (item)
                                      (and (eql grantee (sql-aclitem-grantee item))
                                           (eql grantor (sql-aclitem-grantor item))))
                                    items))
             (item (when position (nth position items))))
        (cond
          ((and revoke-p (not grant-option-p))
           (when item (setf items (remove item items :test #'eq :count 1))))
          ((and revoke-p (not item)) nil)
          (t
           (let ((updated (make-sql-aclitem
                           :grantee grantee :grantor grantor
                           :privileges usage
                           :grant-options (cond (revoke-p 0)
                                                (grant-option-p usage)
                                                (item (sql-aclitem-grant-options item))
                                                (t 0)))))
             (if position
                 (setf (nth position items) updated)
                 (setf items (nconc items (list updated)))))))
        (when (and revoke-p item (logtest usage (sql-aclitem-grant-options item)))
          (setf items (revoke-dependent-language-grants items grantee cascade-p
                                                        (sql-role-memberships))))))
    (sql-routine-metadata-array :aclitem items)))

(defun select-language-grantor (items role superuser-p memberships)
  "Prefer the current role, then the nearest inherited role with a direct grant option.
Membership predicates answer reachability only, so grantor attribution needs
a breadth-first walk. Visit sibling roles in C's member-role index order."
  (when (or superuser-p (eql role +bootstrap-role-oid+))
    (return-from select-language-grantor +bootstrap-role-oid+))
  (let ((queue (make-array 8 :adjustable t :fill-pointer 0))
        (seen (make-hash-table :test #'eql))
        (memberships (sort (copy-list memberships) #'< :key #'second)))
    (setf (gethash role seen) t)
    (vector-push-extend role queue)
    (loop for index from 0
          while (< index (length queue))
          do (let ((candidate (aref queue index)))
               (when (language-acl-grant-option-p items candidate)
                 (return-from select-language-grantor candidate))
               (loop for (nil granted grantee nil nil inherit-p) in memberships
                     when (and inherit-p (eql grantee candidate) (not (gethash granted seen)))
                       do (setf (gethash granted seen) t)
                          (vector-push-extend granted queue)))))
  role)

(defun prepare-language-acl-edit (stream language ast grantees explicit-grantor role superuser-p memberships)
  "Return a staged ACL edit after checking the selected grantor's rights."
  (let* ((oid (second language))
         (name (third language))
         (revoke-p (getf ast :revoke-p))
         (prior (sql-language-acl oid))
         (acl (sql-language-acl-or-default oid prior))
         (items (sql-array-elements acl))
         (grantor (or explicit-grantor
                      (select-language-grantor items role superuser-p memberships)))
         (updated
           (cond ((language-acl-grant-option-p items grantor)
                  (merge-language-acl acl grantees revoke-p (getf ast :grant-option-p)
                                      :grantor grantor :cascade-p (getf ast :cascade-p)))
                 ((sql-language-privilege-p oid grantor t t)
                  (send-notice stream
                               (format nil "no privileges ~a for \"~a\""
                                       (if revoke-p "could be revoked" "were granted") name)
                               "WARNING" (if revoke-p "01006" "01007"))
                  acl)
                 (t
                  (ereport "42501" "permission denied for language ~a" name)))))
    (unless (and prior (equalp prior updated))
      (cons oid updated))))

(defun exec-stage-language-acl (stream ast)
  "Stage trusted-language ACL changes in the WAL-backed catalog transaction."
  (let* ((revoke-p (getf ast :revoke-p))
         (grant-option-p (getf ast :grant-option-p))
         (languages (mapcar (lambda (name)
                              (or (sql-language-entry name)
                                  (ereport "42704" "language \"~a\" does not exist" name)))
                            (getf ast :languages)))
         (grantees (mapcar (lambda (identity)
                             (if (eq identity :public)
                                 0
                                 (sql-privilege-role-identity (sql-role-specifier-name identity))))
                           (getf ast :grantees))))
    (dolist (privilege (getf ast :privileges))
      (unless (string= privilege "usage")
        (ereport "0LP01" "invalid privilege type ~a for language" (string-upcase privilege))))
    (dolist (language languages)
      (unless (fifth language)
        (error 'pg-error :sqlstate "42809"
                         :message (format nil "language \"~a\" is not trusted" (third language))
                         :detail "GRANT and REVOKE are not allowed on untrusted languages, because only superusers can use untrusted languages.")))
    (when (and (not revoke-p) grant-option-p (member 0 grantees))
      (ereport "0LP01" "grant options can only be granted to roles"))
    (multiple-value-bind (role superuser-p) (sql-current-role-identity)
      (let* ((transaction (begin-catalog-ddl))
             (grantor-name (sql-role-specifier-name (getf ast :grantor)))
             (grantor (and grantor-name (sql-privilege-role-identity grantor-name))))
        (with-write-catalog-locks
          (let ((memberships (sql-role-memberships)))
            (when (and grantor (not superuser-p) (not (eql role grantor))
                       (not (sql-role-membership-p role grantor :usage memberships)))
              (ereport "42501" "must inherit privileges of role \"~a\"" grantor-name))
            (let ((edits (loop for language in languages
                               for edit = (prepare-language-acl-edit
                                           stream language ast grantees grantor role superuser-p memberships)
                               when edit collect edit)))
              (when edits
                (admit-staged-catalog-change transaction)
                (when (or *applying-transaction-ddl* (catalog-transaction-capture-ddl-p transaction))
                  (ereport "0A000" "language ACL changes are unsupported during logical capture"))
                (dolist (edit edits)
                  (catalog-transaction-stage transaction :language-acl (car edit) (cdr edit)))))))))
    (send-command-complete stream (if revoke-p "REVOKE" "GRANT"))))

(defun stage-new-table-constraint-indexes (transaction table columns constraints)
  "Create private empty B-trees for a newly staged table's key constraints."
  (let* ((database (catalog-transaction-database transaction))
         (table-name (pg-class-name table))
         (indexes (remove-if-not (lambda (constraint) (member (getf constraint :kind) '(:primary :unique)))
                                 constraints))
         (reserved-names (table-constraint-reserved-names columns constraints))
         (not-null-reservations (table-not-null-reserved-names columns constraints))
         (inline (loop for column in columns
                       for primary = (getf column :primary)
                       when (or primary (getf column :unique))
                         collect (list :kind (if primary :primary :unique)
                                       :name (getf column (if primary :primary-name :unique-name))
                                       :columns (list (getf column :name))
                                       :nulls-not-distinct (and (not primary)
                                                                (getf column :nulls-not-distinct))))))
    (when (> (count :primary (append inline indexes) :key (lambda (c) (getf c :kind))) 1)
      (ereport "42P16" "multiple primary keys for table ~s are not allowed" table-name))
    (flet ((name-in-use-p (db name)
             (declare (ignore db))
             (staged-relation-name-in-use-p transaction name)))
      (dolist (constraint (append inline indexes))
        (let ((index
                (with-write-catalog-locks
                  (let* ((primary (eq (getf constraint :kind) :primary))
                         (attnums (resolve-attnums table (getf constraint :columns)))
                         (include (resolve-attnums table (getf constraint :include)))
                         (name (or (getf constraint :name)
                                   (if primary
                                       (generate-index-name database table-name "pkey" reserved-names #'name-in-use-p)
                                       (generate-unique-index-name database table-name table (append attnums include)
                                                                   reserved-names #'name-in-use-p)))))
                    (check-distinct-constraint-columns table attnums primary)
                    (check-index-definition table attnums)
                    (when primary
                      (dolist (attnum attnums)
                        (catalog-set-column-not-null table (aref (pg-class-columns table) (1- attnum))
                                                     t nil not-null-reservations database)))
                    (when (name-in-use-p database name)
                      (ereport "42P07" "relation ~s already exists" name))
                    (when (table-constraint-name-used-p table name)
                      (ereport "42710" "constraint ~s for relation ~s already exists" name table-name))
                    (make-index-object (allocate-oid) name table attnums
                                       :unique t :primary primary :constraint t :include-columns include
                                       :nulls-not-distinct (getf constraint :nulls-not-distinct))))))
          (if (pg-class-partitioning table)
              (prepare-partition-index table index)
              (catalog-transaction-create-storage (pg-index-relfilenode index) :btree))
          (setf (pg-index-valid-p index) t)
          (with-write-catalog-locks
            (catalog-transaction-stage transaction :index (pg-index-name index) index)))))))

(defun validate-existing-foreign-key (child parent constraint index)
  "Validate a frozen child heap against the referenced index after both writer gates drain."
  (let ((demand (cons child (pg-foreign-key-columns constraint)))
        (probe (prepare-child-foreign-key-probe constraint parent index))
        (cid (1+ (backend-command-id *backend*))))
    (with-fresh-command-snapshot (snapshot cid)
      (heapam-scan
       (pg-class-relfilenode child) (pg-class-columns child) snapshot
       (lambda (tuple)
         (check-for-interrupts)
         (let ((row (htup-values (materialize-select-tuple child tuple snapshot :demand demand))))
           (multiple-value-bind (key status) (encode-child-foreign-key probe row)
             (unless (or (eq status :null)
                         (and (eq status :key) (foreign-key-parent-visible-p parent index key snapshot)))
               (ereport "23503" "insert or update on table ~s violates foreign key constraint ~s"
                        (pg-class-name child) (pg-foreign-key-name constraint))))))))))

(defun admit-staged-foreign-key-ddl (transaction)
  (admit-staged-catalog-change transaction)
  (when (catalog-transaction-capture-ddl-p transaction)
    (ereport "0A000" "foreign key DDL is unsupported during logical capture")))

(defun exec-stage-add-foreign-key (stream ast)
  "Retain both relation gates until the validating descriptor commits."
  (let* ((transaction (begin-catalog-ddl))
         (definition (getf ast :foreign-key))
         (child (with-write-lock (lookup-sql-user-relation (getf ast :table)))))
    (cond
      (child
       (let ((parent (with-write-lock (resolve-table-or-error (getf definition :referenced-table))))
             (replacement nil)
             (constraint nil)
             (index nil))
         (acquire-transaction-relation-locks
          (append (catalog-relation-storage-nodes child)
                  (catalog-relation-storage-nodes parent)))
         (with-write-catalog-locks
           (ensure-current-table child)
           (ensure-current-table parent)
           (reject-logical-transaction-ddl-private-table (pg-class-name child))
           (admit-staged-foreign-key-ddl transaction)
           (setf replacement (copy-pg-class child)
                 constraint (cook-foreign-key child parent definition (allocate-oid))
                 index (find-index-by-oid (pg-foreign-key-referenced-index-oid constraint)))
           (check-supported-foreign-key-options constraint)
           (assign-foreign-key-trigger-oids constraint)
           (catalog-transaction-observe-table transaction parent))
         (when (pg-foreign-key-validated-p constraint)
           (validate-existing-foreign-key child parent constraint index))
         (push constraint (pg-class-foreign-keys replacement))
         (with-write-catalog-locks
           (catalog-transaction-stage transaction :table (pg-class-name child) replacement))))
      ((getf ast :if-exists)
       (send-notice stream (format nil "relation ~s does not exist, skipping" (getf ast :table))))
      (t (ereport "42P01" "relation ~s does not exist" (getf ast :table)))))
  (send-command-complete stream "ALTER TABLE"))

(defun exec-stage-validate-foreign-key (stream ast)
  "Replace the constraint's validation flag only after scanning a stable pair of relations."
  (let* ((transaction (begin-catalog-ddl))
         (name (getf ast :constraint-name))
         (child (with-write-lock (resolve-table-or-error (getf ast :table))))
         (constraint (find name (pg-class-foreign-keys child) :key #'pg-foreign-key-name :test #'string=)))
    (unless constraint
      (ereport "42704" "constraint ~s of relation ~s does not exist" name (pg-class-name child)))
    (unless (pg-foreign-key-validated-p constraint)
      (multiple-value-bind (parent index)
          (with-write-lock
            (values (find-table-by-oid (pg-foreign-key-referenced-table-oid constraint))
                    (find-index-by-oid (pg-foreign-key-referenced-index-oid constraint))))
        (acquire-transaction-relation-locks
         (append (catalog-relation-storage-nodes child)
                 (catalog-relation-storage-nodes parent)))
        (with-write-catalog-locks
          (ensure-current-table child)
          (ensure-current-table parent)
          (admit-staged-foreign-key-ddl transaction)
          (catalog-transaction-observe-table transaction parent))
        (validate-existing-foreign-key child parent constraint index)
        (with-write-catalog-locks
          (let ((replacement (copy-pg-class child))
                (validated (copy-pg-foreign-key constraint)))
            (setf (pg-foreign-key-validated-p validated) t
                  (pg-class-foreign-keys replacement)
                  (substitute validated constraint (pg-class-foreign-keys child)))
            (catalog-transaction-stage transaction :table (pg-class-name child) replacement))))))
  (send-command-complete stream "ALTER TABLE"))

(defun check-supported-foreign-key-options (constraint)
  (unless (and (member (pg-foreign-key-match-type constraint) '(:simple :full))
               (member (pg-foreign-key-update-action constraint) '(:no-action :restrict :cascade :set-null :set-default))
               (member (pg-foreign-key-delete-action constraint) '(:no-action :restrict :cascade :set-null :set-default)))
    (ereport "0A000" "requested foreign key options are not supported")))

(defun stage-new-table-foreign-keys (transaction child definitions)
  "Resolve references after the new table's indexes are staged."
  (let ((references
          (with-write-lock
            (loop for definition in definitions
                  collect (cons definition
                                (resolve-table-or-error (getf definition :referenced-table)))))))
    (acquire-transaction-relation-locks
     (loop for (nil . parent) in references
           unless (eq child parent) append (catalog-relation-storage-nodes parent)))
    (with-write-catalog-locks
      (dolist (reference references)
        (let ((parent (cdr reference)))
          (ensure-current-table parent)
          (catalog-transaction-observe-table transaction parent)
          (let ((constraint (cook-foreign-key child parent (car reference) (allocate-oid))))
            (check-supported-foreign-key-options constraint)
            (assign-foreign-key-trigger-oids constraint)
            (push constraint (pg-class-foreign-keys child))))))))

(defun view-ddl-relation-name (reference creation-p)
  (let ((schema (and (sql-relation-name-p reference)
                     (sql-relation-name-schema reference))))
    (cond ((and schema (not (string= schema "public")))
           (ereport "0A000" "view DDL in schema \"~a\" is not supported" schema))
          ((and creation-p (null schema)) (ensure-sql-creation-schema)))
    (sql-relation-base-name reference)))

(defun admit-staged-view-ddl (transaction)
  (admit-staged-catalog-change transaction)
  (when (or *applying-transaction-ddl* (catalog-transaction-capture-ddl-p transaction))
    (ereport "0A000" "view DDL is unsupported during logical capture")))

(defun view-output-columns (prepared aliases)
  (let ((targets (getf prepared :targets))
        (seen (make-hash-table :test #'equal)))
    (when (> (length aliases) (length targets))
      (ereport "42601" "CREATE VIEW specifies more column names than columns"))
    (map 'vector #'identity
         (loop for target in targets for attnum from 1
               for name = (if aliases (pop aliases) (getf target :name))
               do (when (gethash name seen)
                    (ereport "42701" "column \"~a\" specified more than once" name))
                  (setf (gethash name seen) t)
               collect (make-pg-column :name name :attnum attnum
                                       :type (getf target :type)
                                       :typmod (getf target :typmod)
                                       :collation-oid (or (getf target :collation-oid)
                                                          (expr-collation (getf target :expr))))))))

(defun check-view-replacement-columns (previous columns)
  (let ((old-columns (pg-class-columns previous)))
    (when (> (length old-columns) (length columns))
      (ereport "42P16" "cannot drop columns from view"))
    (loop for old across old-columns for new across columns
          unless (string= (pg-column-name old) (pg-column-name new))
            do (ereport "42P16" "cannot change name of view column \"~a\" to \"~a\""
                        (pg-column-name old) (pg-column-name new))
          unless (and (eq (pg-column-type old) (pg-column-type new))
                      (eql (pg-column-typmod old) (pg-column-typmod new)))
            do (ereport "42P16" "cannot change data type of view column \"~a\""
                        (pg-column-name old))
          do (let ((old-oid (sql-column-collation-oid old))
                   (new-oid (sql-column-collation-oid new)))
               (unless (= old-oid new-oid)
                 (ereport "42P16" "cannot change collation of view column \"~a\" from ~a to ~a"
                          (pg-column-name old)
                          (sql-collation-display-name old-oid)
                          (sql-collation-display-name new-oid)))))))

(defun exec-stage-create-view (stream ast)
  (let* ((name (view-ddl-relation-name (getf ast :name) t))
         (transaction (begin-catalog-ddl)))
    (with-write-catalog-locks
      (let* ((previous (catalog-transaction-lookup transaction :table name))
             (*expanding-view-oids* (when previous (list (pg-class-oid previous)))))
        (when (and (staged-relation-name-in-use-p transaction name)
                   (not (and previous (getf ast :replace))))
          (ereport "42P07" "relation \"~a\" already exists" name))
        (when (and previous (not (pg-class-view-definition previous)))
          (ereport "42809" "\"~a\" is not a view" name))
        (admit-staged-view-ddl transaction)
        (multiple-value-bind (prepared query dependencies attribute-dependencies sequence-dependencies
                              routine-dependencies)
            (analyze-view-query (getf ast :query))
          (let ((columns (view-output-columns prepared (getf ast :aliases))))
            (if previous
                (check-view-replacement-columns previous columns)
                (stage-catalog-row-array-displacement transaction name))
            (loop for column across columns
                  for type = (pg-column-type column)
                  when (member type '(:cstring :cstring-array :record-array))
                    do (ereport "42P16" "column \"~a\" has pseudo-type ~a"
                                (pg-column-name column)
                                (sql-type-display-name (if (eq type :cstring-array) :cstring type))))
            (dolist (oid dependencies)
              (let ((relation (catalog-transaction-find-by-oid transaction :table oid)))
                (when relation
                  (catalog-transaction-observe-table transaction relation))))
            (catalog-transaction-stage
             transaction :table name
             (make-pg-class :oid (if previous (pg-class-oid previous) (allocate-oid))
                            :row-type-oid (if previous (pg-class-row-type-oid previous) (allocate-oid))
                            :row-array-type-oid (if previous (pg-class-row-array-type-oid previous) (allocate-oid))
                            :row-array-name (if previous (pg-class-row-array-name previous)
                                                (catalog-row-array-name (current-database) name))
                            :name name :columns columns
                            :view-definition
                            (make-pg-view-definition
                             :query query :source (getf ast :source)
                             :owner (if previous
                                        (pg-view-definition-owner (pg-class-view-definition previous))
                                        (current-user-name))
                             :dependencies dependencies
                             :attribute-dependencies attribute-dependencies
                             :routine-dependencies routine-dependencies
                             :sequence-dependencies sequence-dependencies)))))))
    (send-command-complete stream "CREATE VIEW")))

(defun dependent-views (relations oid &optional attnum)
  "Find views directly dependent on the relation or on its specified attribute."
  (loop for candidate being the hash-values of relations
        for definition = (pg-class-view-definition candidate)
        when (and definition
                  (if attnum
                      (member (list oid attnum)
                              (pg-view-definition-attribute-dependencies definition)
                              :test #'equal)
                      (member oid (pg-view-definition-dependencies definition))))
          collect candidate))

(defun stage-dependent-view-drops (transaction roots cascade-p &optional attnum)
  "Check or stage views depending on relations or indexes in ROOTS."
  (let ((relations (catalog-transaction-merged-name-map transaction :table))
        (seen (make-hash-table :test #'eql))
        (pending (mapcar (lambda (relation) (cons relation attnum)) roots))
        (drops nil))
    (labels ((object-oid (relation)
               (etypecase relation
                 (pg-class (pg-class-oid relation))
                 (pg-index (pg-index-oid relation))))
             (object-name (relation)
               (etypecase relation
                 (pg-class (pg-class-name relation))
                 (pg-index (pg-index-name relation)))))
      (dolist (root roots) (setf (gethash (object-oid root) seen) t))
      (loop while pending
            for (relation . attribute) = (pop pending)
            do (dolist (dependent (dependent-views relations (object-oid relation) attribute))
                 (unless (gethash (pg-class-oid dependent) seen)
                   (unless cascade-p
                     (ereport "2BP01" "view ~s depends on ~s" (pg-class-name dependent)
                              (object-name relation)))
                   (setf (gethash (pg-class-oid dependent) seen) t)
                   (push dependent drops)
                   (push (cons dependent nil) pending)))))
    (when drops (admit-staged-view-ddl transaction))
    (dolist (view drops)
      (catalog-transaction-stage transaction :table (pg-class-name view) nil))))

(defun exec-stage-drop-view (stream ast)
  (let ((transaction (begin-catalog-ddl))
        (cascade-p (getf ast :cascade))
        (roots nil)
        (cascade nil))
    (with-write-lock
      (dolist (reference (getf ast :names))
        (let* ((name (view-ddl-relation-name reference nil))
               (relation (lookup-sql-relation reference)))
          (cond ((and relation (pg-class-view-definition relation))
                 (pushnew relation roots))
                ((or relation
                     (and (or (sql-relation-name-p reference)
                              (member "public" (effective-sql-search-path) :test #'string=))
                          (staged-relation-name-in-use-p transaction name)))
                 (ereport "42809" "\"~a\" is not a view" name))
                ((getf ast :if-exists)
                 (send-notice stream (format nil "view ~s does not exist, skipping" name)
                              "NOTICE" "42P01"))
                (t (ereport "42P01" "view \"~a\" does not exist" name)))))
      (when (and roots cascade-p)
        (setf cascade (multiple-value-list (plan-stored-regclass-cascade transaction roots)))))
    (when roots
      (acquire-transaction-relation-locks
       (append (loop for dependency in (third cascade)
                     collect (pg-class-relfilenode (first dependency)))
               (with-write-lock (cascade-index-relation-locks (fourth cascade)))))
      (with-write-catalog-locks
        (dolist (view roots) (ensure-current-table view))
        (admit-staged-view-ddl transaction)
        (if cascade-p
            (apply #'stage-stored-regclass-cascade transaction cascade)
            (check-stored-regclass-drop-dependencies (catalog-transaction-database transaction) roots))
        (stage-dependent-view-drops transaction roots cascade-p)
        (dolist (view roots)
          (catalog-transaction-stage transaction :table (pg-class-name view) nil))))
    (send-command-complete stream "DROP VIEW")))
