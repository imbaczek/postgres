;;;; Check copy schemas and replay the initial native catalog snapshot.

(in-package #:pg)

(defun logical-validate-client-schema (table source-columns target-columns)
  (unless (= (length source-columns) (length target-columns))
    (error "source and target schemas differ for table ~a" table))
  (loop for source in source-columns
        for target in target-columns
        do (unless (and (string= (pg-client-column-name source)
                                 (pg-client-column-name target))
                        (= (pg-client-column-type-oid source)
                           (pg-client-column-type-oid target))
                        (= (pg-client-column-typmod source)
                           (pg-client-column-typmod target))
                        (logical-type-supported-p
                         (pg-client-column-type-oid source)))
             (error "source and target schemas differ at table ~a column ~a"
                    table (pg-client-column-name source)))))

(defun logical-table-schema (client table &optional public-p)
  (multiple-value-bind (rows columns tag)
      (pg-client-query client (format nil "SELECT * FROM ~a~a LIMIT 0" (if public-p "public." "") table))
    (declare (ignore rows tag))
    columns))

(defun logical-table-identity-signature (client table)
  ;; PostgreSQL pgoutput.c marks replica-identity columns in Relation messages.
  ;; This catalog probe lets the copier reject a subscriber whose own identity
  ;; would re-encode an apply transaction with a larger key list.
  (let* ((rows
           (pg-client-query
            client
            (format nil "SELECT pg_lisp_replica_identity_columns(~a)"
                    (logical-sql-literal table))))
         (row (first rows)))
    (unless row
      (error "could not inspect replica identity for table ~a" table))
    (aref row 0)))

(defun logical-validate-copy-schema (source target table)
  (let ((source-columns (logical-table-schema source table))
        (target-columns (logical-table-schema target table))
        (source-identity (logical-table-identity-signature source table))
        (target-identity (logical-table-identity-signature target table)))
    (unless source-columns
      (error "source table ~a has no supported columns" table))
    (unless (plusp (length source-identity))
      (error "source table ~a has no usable replica identity" table))
    (logical-validate-client-schema table source-columns target-columns)
    (unless (string= source-identity target-identity)
      (error "source and target replica identities differ for table ~a" table))
    source-columns))

(defun logical-read-replication-bootstrap (client)
  (let* ((rows (logical-target-query
                client "SELECT pg_lisp_replication_bootstrap()"))
         (row (first rows)))
    (unless (and row (stringp (aref row 0)))
      (error "replication bootstrap query returned no schema description"))
    ;; The projection validates all raw entries and owners before filtering,
    ;; so malformed metadata cannot reach target schema creation.
    (logical-replication-bootstrap-view
     (logical-read-data-string (aref row 0)))))

(defun logical-find-bootstrap-object (name objects key-function)
  (find name objects :key key-function :test #'string=))

(defun logical-bootstrap-create-schema (target bootstrap-view &optional existing-view)
  "Apply missing table definitions from the validated bootstrap.
Existing tables were validated for compatibility; skip their full definitions,
including appended NOT VALID ALTERs, rather than reinstalling constraints."
  (dolist (entry (getf bootstrap-view :sequences))
    (logical-target-query target (getf entry :definition)))
  (dolist (entry (getf bootstrap-view :tables))
    (unless (find (getf entry :name) (getf existing-view :tables)
                  :key (lambda (table) (getf table :name)) :test #'string=)
      (logical-target-query target (getf entry :sql))))
  (dolist (entry (getf bootstrap-view :indexes))
    (logical-target-query target (getf entry :sql))))

(defun logical-bootstrap-set-sequence-state (target bootstrap)
  (dolist (entry (getf bootstrap :sequences))
    (let* ((state (getf entry :state))
           (name (getf state :name)))
      (logical-target-query
       target
       (format nil "SELECT setval(~a, ~d, ~a)"
               (logical-sql-literal name) (getf state :last)
               (if (getf state :called) "true" "false"))))))

(defun logical-validate-existing-replication-bootstrap
    (source-client target-client source target options)
  "Reject target drift before bootstrap can create or reset anything."
  (unless (logical-schema-contract-subset-compatible-p
           (logical-bootstrap-schema-contract source)
           (logical-bootstrap-schema-contract target))
    (error "target has existing schema definitions that differ from source"))
  (let ((source-names (mapcar (lambda (entry) (getf entry :name))
                              (getf source :tables))))
    (dolist (table (logical-subscription-options-tables options))
      (unless (member table source-names :test #'string=)
        (error "allowlisted source table ~a does not exist" table)))
    (dolist (source-table (getf source :tables))
      (let* ((name (getf source-table :name))
             (target-table
               (logical-find-bootstrap-object
                name (getf target :tables) (lambda (entry) (getf entry :name)))))
        (when target-table
          (logical-validate-client-schema
           name (logical-table-schema source-client name)
           (logical-table-schema target-client name))
          (when (member name (logical-subscription-options-tables options)
                        :test #'string=)
            (logical-validate-copy-schema source-client target-client name))))))
  (values))

(defun logical-validate-replication-bootstrap
    (source-client target-client source target options)
  ;; Compare the full implemented object set after creating source objects that
  ;; were absent on an empty or compatible target. Sequence values are excluded.
  (unless (equal (logical-bootstrap-schema-contract source)
                 (logical-bootstrap-schema-contract target))
    (error "source and target supported schema definitions differ"))
  (let ((source-names (mapcar (lambda (entry) (getf entry :name))
                              (getf source :tables))))
    (dolist (table (logical-subscription-options-tables options))
      (unless (member table source-names :test #'string=)
        (error "allowlisted source table ~a does not exist" table))))
  (dolist (table (getf source :tables))
    (let* ((name (getf table :name))
           (source-columns (logical-table-schema source-client name))
           (target-columns (logical-table-schema target-client name)))
      (logical-validate-client-schema name source-columns target-columns)))
  (values))

(defun logical-reset-target-tables (target tables)
  (logical-target-transaction
   target
   (lambda ()
     (dolist (table tables)
       (logical-target-query target (format nil "TRUNCATE TABLE ~a" table)))))
  (values))
