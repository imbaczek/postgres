;;;; exec_table_alter.lisp -- Table alterations, DO setup, and role changes.

(in-package #:pg)

(defun exec-alter-table-using-index (db table ast primary)
  (let* ((index-name (getf ast :using-index))
         (idx (with-write-lock (lookup-index index-name))))
    (unless idx
      (ereport "42704" "index \"~a\" does not exist" index-name))
    (with-table-ddl (table :ast ast :refresh-snapshot t
                           :indexes (list idx)
                           :wait-readers t)
      ;; Recheck after waiting for both the heap and index readers.
      (setf idx (refresh-index-ddl-target index-name idx))
      (unless (pg-index-valid-p idx)
        (ereport "55000" "index \"~a\" is not valid" index-name))
      (when (pg-index-constraint-owned-p idx)
        (ereport "55000"
                 "index \"~a\" is already associated with a constraint"
                 index-name))
      (unless (= (pg-index-table-oid idx) (pg-class-oid table))
        (ereport "55000" "index \"~a\" does not belong to table \"~a\""
                 index-name (pg-class-name table)))
      (unless (pg-index-unique-p idx)
        (ereport "42809" "\"~a\" is not a unique index" index-name))
      (when (index-has-expressions-p idx)
        (ereport "42809" "index ~s has expressions or a predicate" index-name))
      (check-distinct-constraint-columns table (pg-index-columns idx) primary)
      (when primary
        (when (find-if #'pg-index-primary-p (table-indexes table))
          (ereport "42P16"
                   "multiple primary keys for table \"~a\" are not allowed"
                   (pg-class-name table)))
        (when (pg-index-nulls-not-distinct-p idx)
          (ereport "42P16"
                   "primary keys cannot use NULLS NOT DISTINCT indexes"))
        (check-not-null-existing table (pg-index-columns idx)
                                 (getf ast :constraint-name)))
      (let* ((new-name (or (getf ast :constraint-name)
                           (pg-index-name idx))))
        (when (table-constraint-name-used-p table new-name)
          (ereport "23505" "constraint ~s already exists" new-name))
        (unless (string= new-name (pg-index-name idx))
          (check-new-relation-name db new-name))
        (with-catalog-mutation-rollback (db)
          (when primary
            (dolist (attnum (pg-index-columns idx))
              (setf (pg-column-notnull
                     (aref (pg-class-columns table) (1- attnum)))
                    t))
            (setf (pg-index-primary-p idx) t))
          (setf (pg-index-constraint-p idx) t)
          (unless (string= new-name (pg-index-name idx))
            (rename-index* db (pg-index-name idx) new-name))
          (save-catalog :final-ddl-p t :logical-event
                        (logical-catalog-event-for-ast ast)))))))

(defun exec-alter-table-constraint (stream db table ast)
  (let* ((name (getf ast :constraint-name))
         (action (getf ast :action))
         (if-exists (getf ast :constraint-if-exists))
         (original (with-write-lock
                     (gethash name (database-indexes db)))))
    (with-table-ddl (table :ast ast :indexes (when original (list original))
                           :wait-readers t)
      (let* ((idx (gethash name (database-indexes db)))
             (belongs-to-table
               (and idx
                    (= (pg-index-table-oid idx) (pg-class-oid table))
                    (pg-index-constraint-owned-p idx))))
        (unless (eq original idx)
          (ereport "55000" "constraint \"~a\" changed while waiting for lock"
                   name))
        (unless belongs-to-table
          (if (and (eq action :drop-constraint) if-exists)
              (progn
                (send-notice stream
                             (format nil "constraint \"~a\" of relation \"~a\" does not exist, skipping"
                                     name (pg-class-name table)))
                (return-from exec-alter-table-constraint nil))
              (ereport "42704"
                       "constraint \"~a\" of relation \"~a\" does not exist"
                       name (pg-class-name table))))
        (with-catalog-mutation-rollback (db)
          (case action
            (:rename-constraint
             (rename-index* db name (getf ast :new-name)))
            (:drop-constraint
             (check-no-dependent-view idx (database-tables db))
             (drop-index* db name)))
          (save-catalog :final-ddl-p t :logical-event
                        (logical-catalog-event-for-ast ast)))))
    t))

(defun exec-alter-table-replace-primary (stream db table actions ast)
  (unless (and (= (length actions) 2)
               (eq (getf (first actions) :action) :drop-constraint)
               (eq (getf (second actions) :action) :add-primary-key)
               (getf (second actions) :using-index))
    (ereport "0A000"
             "only DROP CONSTRAINT followed by ADD PRIMARY KEY USING INDEX is supported in multi-action ALTER TABLE"))
  (let* ((drop-action (first actions))
         (add-action (second actions))
         (old-name (getf drop-action :constraint-name))
         (old-if-exists (getf drop-action :constraint-if-exists))
         (index-name (getf add-action :using-index))
         (original-old-idx nil)
         (original-new-idx nil))
    (with-write-lock
      (setf original-old-idx (gethash old-name (database-indexes db))
            original-new-idx (gethash index-name (database-indexes db))))
    (with-table-ddl (table :ast ast :refresh-snapshot t
                           :indexes (remove nil
                                            (list original-old-idx
                                                  original-new-idx))
                           :wait-readers t)
      (let* ((old-idx (gethash old-name (database-indexes db)))
             (old-constraint
               (and old-idx
                    (= (pg-index-table-oid old-idx) (pg-class-oid table))
                    (pg-index-constraint-owned-p old-idx)
                    old-idx))
             (new-idx (gethash index-name (database-indexes db)))
             (new-name (or (getf add-action :constraint-name)
                           index-name)))
        (unless (and (eq original-old-idx old-idx)
                     (eq original-new-idx new-idx))
          (ereport "55000" "index metadata changed while waiting for lock"))
        (unless old-constraint
          (if old-if-exists
              (send-notice stream
                           (format nil "constraint \"~a\" of relation \"~a\" does not exist, skipping"
                                   old-name (pg-class-name table)))
              (ereport "42704" "constraint \"~a\" of relation \"~a\" does not exist"
                       old-name (pg-class-name table))))
        (unless new-idx
          (ereport "42704" "index \"~a\" does not exist" index-name))
        (unless (= (pg-index-table-oid new-idx) (pg-class-oid table))
          (ereport "55000" "index \"~a\" does not belong to table \"~a\""
                   index-name (pg-class-name table)))
        (unless (pg-index-unique-p new-idx)
          (ereport "42809" "\"~a\" is not a unique index" index-name))
        (when (pg-index-constraint-owned-p new-idx)
          (ereport "55000"
                   "index \"~a\" is already associated with a constraint"
                   index-name))
        (when (pg-index-nulls-not-distinct-p new-idx)
          (ereport "42P16"
                   "primary keys cannot use NULLS NOT DISTINCT indexes"))
        (when (find-if (lambda (idx)
                         (and (pg-index-primary-p idx)
                              (not (eq idx old-constraint))))
                       (table-indexes table))
          (ereport "42P16"
                   "multiple primary keys for table \"~a\" are not allowed"
                   (pg-class-name table)))
        (when (index-has-expressions-p new-idx)
          (ereport "42809" "index ~s has expressions or a predicate" index-name))
        (check-distinct-constraint-columns table (pg-index-columns new-idx) t)
        (check-not-null-existing table (pg-index-columns new-idx) new-name)
        (when (or (gethash new-name (database-tables db))
                  (let ((named (gethash new-name (database-indexes db))))
                    (and named
                         (not (eq named old-constraint))
                         (not (eq named new-idx)))))
          (ereport "42P07" "relation \"~a\" already exists" new-name))
        (when (find new-name (pg-class-checks table) :key (lambda (check) (getf check :name)) :test #'string=)
          (ereport "42710" "constraint ~s already exists" new-name))
        (with-catalog-mutation-rollback (db)
          (when old-constraint
            (check-no-dependent-view old-constraint (database-tables db))
            (drop-index* db old-name))
          (setf (pg-index-primary-p new-idx) t
                (pg-index-constraint-p new-idx) t)
          (dolist (attnum (pg-index-columns new-idx))
            (setf (pg-column-notnull
                   (aref (pg-class-columns table) (1- attnum)))
                  t))
          (unless (string= new-name (pg-index-name new-idx))
            (rename-index* db (pg-index-name new-idx) new-name))
          (save-catalog :final-ddl-p t :logical-event
                        (logical-catalog-event-for-ast ast)))))))

(defun exec-alter-column-storage (db table ast)
  "Change a column's policy for future tuples and publish the catalog change."
  (with-table-ddl (table :ast ast :refresh-snapshot t)
    (let* ((name (getf ast :column))
           (column (find-column table name))
           (requested (getf ast :storage)))
      (unless column
        (if (member name '("ctid" "xmin" "xmax" "cmin" "cmax" "tableoid") :test #'string=)
            (ereport "0A000" "cannot alter system column ~s" name)
            (ereport "42703" "column ~s does not exist" name)))
      (let* ((default (sql-type-storage-code (pg-column-type column)))
             (storage (cond ((string-equal requested "default") default)
                            ((string-equal requested "plain") #\p)
                            ((string-equal requested "external") #\e)
                            ((string-equal requested "extended") #\x)
                            ((string-equal requested "main") #\m)
                            (t (ereport "22023" "invalid storage type ~s" requested)))))
        (when (and (char= default #\p) (char/= storage #\p))
          (ereport "0A000" "column data type ~a can only have storage PLAIN"
                   (sql-type-catalog-name (pg-column-type column))))
        (with-catalog-mutation-rollback (db)
          (let ((replacement (copy-pg-column column))
                (columns (copy-seq (pg-class-columns table))))
            (setf (pg-column-storage replacement) storage
                  (aref columns (1- (pg-column-attnum column))) replacement
                  (pg-class-columns table) columns))
          (save-catalog :final-ddl-p t :logical-event (logical-catalog-event-for-ast ast)))))))

(defun exec-alter-table (stream ast)
  (let* ((name (getf ast :table))
         (primary (eq (getf ast :action) :add-primary-key))
         (db nil)
         (table nil))
    (with-write-lock
      (setf db (current-database)
            table (lookup-sql-user-relation name)))
    (unless table
      (if (getf ast :if-exists)
          (progn
            (send-notice stream
                         (format nil "relation \"~a\" does not exist, skipping"
                                 name))
            (send-command-complete stream "ALTER TABLE")
            (return-from exec-alter-table nil))
          (ereport "42P01" "relation \"~a\" does not exist" name)))
    (cond
      ((eq (getf ast :action) :set-storage)
       (exec-alter-column-storage db table ast))
      ((or (member (getf ast :action) '(:set-default :drop-default :add-check :validate-constraint))
           (and (member (getf ast :action) '(:rename-constraint :drop-constraint))
                (find (getf ast :constraint-name) (pg-class-checks table)
                      :key (lambda (check) (getf check :name)) :test #'string=)))
       (exec-alter-stored-expression stream db table ast))
      ((getf ast :actions)
       (exec-alter-table-replace-primary
        stream db table (getf ast :actions) ast))
      ((getf ast :using-index)
       (exec-alter-table-using-index db table ast primary))
      ((member (getf ast :action) '(:rename-constraint :drop-constraint))
       (exec-alter-table-constraint stream db table ast))
      (t
       (let ((attnums (resolve-attnums table (getf ast :columns))))
         (check-distinct-constraint-columns table attnums primary)
         (with-table-ddl (table :ast ast :refresh-snapshot t)
           (when (and primary
                      (find-if #'pg-index-primary-p (table-indexes table)))
             (ereport "42P16"
                      "multiple primary keys for table \"~a\" are not allowed"
                      name))
           (when primary
             (check-not-null-existing table attnums (getf ast :constraint-name)))
           (let* ((*catalog-save-error-after-durable-p* nil)
                  (durable-generation *catalog-durable-generation*)
                  (previous-notnull
                    (when primary
                      (mapcar (lambda (attnum)
                                (cons attnum
                                      (pg-column-notnull
                                       (aref (pg-class-columns table)
                                             (1- attnum)))))
                              attnums)))
                  (reserved-names
                    (append (mapcar (lambda (check) (getf check :name)) (pg-class-checks table))
                            (mapcar #'pg-foreign-key-name (pg-class-foreign-keys table))))
                  (constraint-name (getf ast :constraint-name))
                  (index-name
                    (cond ((member constraint-name reserved-names :test #'equal)
                           (ereport "42710" "constraint ~s for relation ~s already exists"
                                    constraint-name name))
                          (constraint-name)
                          (primary (generate-index-name db name "pkey" reserved-names))
                          (t (generate-unique-index-name db name table attnums reserved-names))))
                  (idx (create-index*
                        db index-name
                        table attnums :unique t :primary primary
                        :constraint t
                        :nulls-not-distinct
                        (getf ast :nulls-not-distinct))))
             (with-error-cleanup
                 (e (unless (or *catalog-save-error-after-durable-p*
                                (> *catalog-durable-generation* durable-generation))
                      (progn
                        (drop-index* db (pg-index-name idx))
                        (dolist (entry previous-notnull)
                          (setf (pg-column-notnull
                                 (aref (pg-class-columns table)
                                       (1- (car entry))))
                                (cdr entry))))))
               (build-unique-index idx table (pg-index-name idx))
               (when primary
                 (dolist (attnum attnums)
                   (setf (pg-column-notnull
                          (aref (pg-class-columns table)
                                (1- attnum)))
                         t)))
               (fsync-index idx)
               (save-catalog :final-ddl-p t :logical-event
                             (logical-catalog-event-for-ast ast))))))))
    (send-command-complete stream "ALTER TABLE")))

;;; ---- simple-query execution ----

;;; ---- simple-query execution ----

(defun commit-ddl-and-flush-responses (responses)
  "Commit a DDL command before sending its deferred success and notice replies."
  (commit-transaction)
  (flush-logical-ddl-deferred-responses responses))

(defun do-statement-block (ast)
  "Validate DO options and compile the supported PL/pgSQL source."
  (let ((source nil) (source-p nil) (language nil) (language-p nil))
    (dolist (option (getf ast :options))
      (ecase (car option)
        (:source
         (when source-p (ereport "42601" "conflicting or redundant options"))
         (setf source (cdr option) source-p t))
        (:language
         (when language-p (ereport "42601" "conflicting or redundant options"))
         (setf language (cdr option) language-p t))))
    (unless source-p (ereport "42601" "no inline code specified"))
    (unless (or (not language-p) (string= language "plpgsql"))
      (if (member language '("sql" "c" "internal") :test #'string=)
          (ereport "0A000" "language ~a does not support inline code execution" language)
          (ereport "42704" "language ~a does not exist" language)))
    (compile-do-source source)))

(defun exec-role-change (stream ast)
  (when (backend-transaction-read-only-p)
    (ereport "25006" "cannot change roles in a read-only transaction"))
  (unless (string= (backend-startup-user *backend*) "postgres")
    (ereport "42501" "permission denied to change roles"))
  (when (or (backend-xid *backend*) (backend-final-ddl-committed-p *backend*))
    (ereport "0A000" "role changes cannot share a transaction with data or other catalog changes"))
  (stage-catalog-role-change *backend* ast)
  (send-command-complete stream (ecase (getf ast :type)
                                  (:create-role "CREATE ROLE")
                                  (:alter-role "ALTER ROLE")
                                  (:grant-role-function "GRANT"))))
