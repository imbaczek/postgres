;;;; Build the DDL event from the approved AST and the catalog's cooked definitions.

(in-package #:pg)

(defun logical-storage-ddl-replay-ast (ast)
  "Keep resolved public targets in the base-name format used by replay."
  (let ((replay (copy-list ast)))
    (case (getf replay :type)
      ((:create-table :create-sequence) (remf replay :schema))
      ((:create-index :alter-table)
       (setf (getf replay :table) (sql-relation-base-name (getf replay :table))))
      (:drop-table
       (setf (getf replay :names) (mapcar #'sql-relation-base-name (getf replay :names)))))
    replay))

(defun catalog-index-replay-ast (cooked-sql)
  "Build an effective CREATE INDEX from the canonical catalog definition."
  (let ((ast (first (parse-statements cooked-sql))))
    (remf ast :if-not-exists)
    ast))

(defun logical-catalog-ddl-envelope (ast)
  "Return a DDL envelope for later encoding during WAL publication."
  ;; PostgreSQL's pgoutput Relation messages describe row shape; PostgreSQL does
  ;; not stream DDL. This extension carries strict before/after catalog shapes
  ;; alongside supported DDL so a subscriber can reject drift before applying.
  (unless (member (getf ast :type)
                  '(:create-publication :alter-publication :drop-publication))
    (let* ((database (current-database))
           (database-oid (database-oid database))
           (schema-before
             (or *logical-source-schema-precondition*
                 (logical-current-schema-contract-under-write-lock)))
           (schema-after (logical-current-schema-contract-under-write-lock))
           (index-definition
             (when (and (eq (getf ast :type) :create-index)
                        (expression-index-definition-p ast))
               (find (getf ast :name) (getf schema-after :indexes)
                     :key (lambda (entry) (getf entry :name)) :test #'string=)))
           (replay-ast
             (if index-definition
                 ;; Share the cooked definition with bootstrap. Parsing the
                 ;; original source expression can repeat session-dependent casts.
                 (catalog-index-replay-ast (getf index-definition :sql))
                 (logical-storage-ddl-replay-ast ast))))
      (list :schema-contract-version 1
            :database-oid database-oid
            :ast replay-ast
            :schema-before schema-before
            :schema-after schema-after))))

(defun defer-logical-catalog-ddl (envelope)
  "Capture the DDL snapshot now and defer serialization until a reader needs it."
  (when envelope
    (let ((database-oid (getf envelope :database-oid)))
      (make-pending-catalog-event database-oid
                                  (lambda () (logical-encode-catalog-ddl database-oid envelope))))))

(defun logical-catalog-event-for-ast (ast)
  (defer-logical-catalog-ddl (logical-catalog-ddl-envelope ast)))
