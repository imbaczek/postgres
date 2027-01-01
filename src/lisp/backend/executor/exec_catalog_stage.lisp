;;;; Choose DDL admission and logical capture before staging catalog changes.

(in-package #:pg)

(defun send-relation-exists-notice (stream name)
  (send-notice stream (format nil "relation \"~a\" already exists, skipping" name)
               "NOTICE" "42P07"))

(defun find-not-null-constraint-column (table name)
  (find-if (lambda (column)
             (and (not (pg-column-dropped-p column))
                  (pg-column-notnull column)
                  (equal name (getf (pg-column-not-null-constraint column) :name))))
           (pg-class-columns table)))

(defun staged-constraint-change-p (ast &key savepoint-p)
  "Classify constraint edits that can use a private catalog. A local DROP
must recheck even a missing name after waiting for a competing ADD.
Subscriber no-ops still require the final DDL schema precondition."
  (when (eq (getf ast :type) :alter-table)
    (let ((actions (or (getf ast :actions) (list ast))))
      (when (every (lambda (item) (member (getf item :action)
                                          '(:rename-constraint :drop-constraint :add-foreign-key)))
                   actions)
        (with-write-lock
          (let ((table (lookup-sql-user-relation (getf ast :table))))
            (and table
                 (loop for item in actions
                       for name = (getf item :constraint-name)
                       always (or (eq (getf item :action) :add-foreign-key)
                                  (find-foreign-key-constraint table name)
                                  (and (not savepoint-p) (find-not-null-constraint-column table name))
                                  (and (eq (getf item :action) :drop-constraint)
                                       (not (or *logical-event-schema-contract* *logical-event-apply-id*))
                                       (not (table-constraint-name-used-p table name nil))))))))))))

(defun staged-table-alteration-p (ast &optional (include-defaults-p t))
  (and (eq :alter-table (getf ast :type))
       (flet ((supported-action-p (action)
                (let ((kind (getf action :action)))
                  (or (member kind '(:add-foreign-key :add-column :drop-column :rename-column :set-not-null
                                     :drop-not-null :alter-column-type :set-autovacuum-options
                                     :reset-autovacuum-options))
                      (and include-defaults-p (member kind '(:set-default :drop-default)))))))
         (or (eq (getf ast :action) :owner)
             (supported-action-p ast)
             (some #'supported-action-p (getf ast :actions))
             (staged-constraint-change-p ast)))))

(defun foreign-key-create-ddl-p (ast)
  (and (eq (getf ast :type) :create-table)
       (find :foreign-key (getf ast :constraints) :key (lambda (constraint) (getf constraint :kind)))))

(defun foreign-key-validation-ddl-p (ast)
  (and (eq (getf ast :type) :alter-table)
       (eq (getf ast :action) :validate-constraint)
       (with-write-lock
         (let ((table (lookup-sql-user-relation (getf ast :table))))
           (and table
                (find-foreign-key-constraint table (getf ast :constraint-name)))))))

(defun stageable-catalog-ddl-p (ast &optional (partition-p (partition-catalog-ddl-p ast)))
  (or partition-p
      (and (eq :drop-sequence (getf ast :type)) (getf ast :cascade))
      (staged-table-alteration-p ast)
      (foreign-key-validation-ddl-p ast)
      (and (member (getf ast :type) '(:create-table :drop-table :create-view :drop-view :create-index :drop-index
                                      :create-function :alter-function :drop-function :comment-function :language-acl :table-acl))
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

(defun single-constraint-drop-p (ast)
  (and (eq (getf ast :type) :alter-table)
       (eq (getf ast :action) :drop-constraint)
       (not (getf ast :actions))))

(defun catalog-ddl-mode (ast)
  "A single DROP may find a newly installed constraint after relation admission.
Keep both publication paths available until the target is stable."
  (cond ((partition-catalog-ddl-p ast) :partition)
        ((and (stageable-catalog-ddl-p ast nil)
              (or (member (getf ast :type) '(:create-view :drop-view :create-function :alter-function :drop-function
                                             :comment-function :language-acl :table-acl))
                  (and (member (getf ast :type) '(:drop-table :drop-index :drop-sequence)) (getf ast :cascade))
                  (staged-table-alteration-p ast nil)
                  (foreign-key-create-ddl-p ast)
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

(defun logical-ddl-active-p (transaction)
  "True when DDL must be replayable by the subscriber or is being applied there.
Publisher-only checks still use CATALOG-TRANSACTION-CAPTURE-DDL-P directly."
  (or *applying-transaction-ddl* (catalog-transaction-capture-ddl-p transaction)))

(defun admit-local-catalog-change (transaction reason)
  "Perform normal slot admission before checking a restriction on both peers.
Call after detecting an effective change, with the write and catalog locks held."
  (admit-staged-catalog-change transaction)
  (when (logical-ddl-active-p transaction)
    (ereport "0A000" "~a" reason)))

(defun admit-staged-view-ddl (transaction)
  (admit-local-catalog-change transaction "view DDL is unsupported during logical capture"))

(defun admit-partition-ddl (transaction)
  "Partition hierarchy changes require the native catalog WAL contract.
The logical schema format cannot represent the relationship."
  (check-partition-publications (catalog-transaction-database transaction))
  (reject-active-logical-subscriber (catalog-transaction-database transaction))
  (when (logical-ddl-active-p transaction)
    (ereport "0A000" "partition DDL is unsupported during logical replication")))
