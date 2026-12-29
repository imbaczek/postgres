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
      (when (pg-index-constraint-p idx)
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
                   "primary keys cannot use NULLS NOT DISTINCT indexes")))
      (let* ((new-name (or (getf ast :constraint-name)
                           (pg-index-name idx))))
        (unless (string= new-name (pg-index-name idx))
          (check-new-relation-name db new-name))
        (with-catalog-mutation-rollback (db)
          (when primary
            (dolist (attnum (pg-index-columns idx))
              (catalog-set-column-not-null table (aref (pg-class-columns table) (1- attnum)) t)))
          ;; Check generated NOT NULL names before marking this index constraint-owned.
          (when (table-constraint-name-used-p table new-name db)
            (ereport "23505" "constraint ~s already exists" new-name))
          (when primary
            ;; PostgreSQL validates existing rows after the catalog name checks.
            (check-not-null-existing table (pg-index-columns idx) nil)
            (setf (pg-index-primary-p idx) t))
          (setf (pg-index-constraint-p idx) t
                (pg-index-constraint-oid idx) (allocate-oid))
          (unless (string= new-name (pg-index-name idx))
            (rename-index* db (pg-index-name idx) new-name))
          (save-catalog :final-ddl-p t :logical-event
                        (logical-catalog-event-for-ast ast)))))))

(defun find-not-null-constraint-column (table name)
  (find-if (lambda (column)
             (and (not (pg-column-dropped-p column))
                  (pg-column-notnull column)
                  (equal name (getf (pg-column-not-null-constraint column) :name))))
           (pg-class-columns table)))

(defun exec-alter-table-constraint (stream db table ast)
  (let* ((name (getf ast :constraint-name))
         (action (getf ast :action))
         (if-exists (getf ast :constraint-if-exists))
         (original (with-write-lock
                     (gethash name (database-indexes db)))))
    (with-table-ddl (table :ast ast :indexes (when original (list original))
                           :wait-readers t)
      (let* ((idx (gethash name (database-indexes db)))
             (column (find-not-null-constraint-column table name))
             (belongs-to-table
               (and idx
                    (= (pg-index-table-oid idx) (pg-class-oid table))
                    (pg-index-constraint-p idx))))
        (unless (eq original idx)
          (ereport "55000" "constraint \"~a\" changed while waiting for lock"
                   name))
        (unless (or column belongs-to-table)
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
             (let ((new-name (getf ast :new-name)))
               (when (table-constraint-name-used-p table new-name db)
                 (ereport "42710" "constraint ~s for relation ~s already exists"
                          new-name (pg-class-name table)))
               (if column
                   (let ((identity (copy-list (pg-column-not-null-constraint column))))
                     (setf (getf identity :name) new-name
                           (pg-column-not-null-constraint column) identity))
                   (rename-index* db name new-name))))
            (:drop-constraint
             (if column
                 (progn
                   (when (some (lambda (index)
                                 (and (pg-index-primary-p index)
                                      (member (pg-column-attnum column)
                                              (pg-index-columns index))))
                               (table-indexes table))
                     (ereport "42P16" "column ~s is in a primary key"
                              (pg-column-name column)))
                   (catalog-set-column-not-null table column nil))
                 (progn
                   (check-no-dependent-view idx (database-tables db))
                   (drop-index* db name)))))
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
                    (pg-index-constraint-p old-idx)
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
        (when (pg-index-constraint-p new-idx)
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
        (with-catalog-mutation-rollback (db)
          (when old-constraint
            (check-no-dependent-view old-constraint (database-tables db))
            (drop-index* db old-name))
          (dolist (attnum (pg-index-columns new-idx))
            (catalog-set-column-not-null table (aref (pg-class-columns table) (1- attnum)) t))
          (when (table-constraint-name-used-p table new-name db)
            (ereport "23505" "constraint ~s already exists" new-name))
          (setf (pg-index-primary-p new-idx) t
                (pg-index-constraint-p new-idx) t
                (pg-index-constraint-oid new-idx) (allocate-oid))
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
            table (lookup-sql-user-relation name t))
      (when (and (partition-table-p table) (partition-constraint-ddl-p ast))
        (invoke-restart 'stage-partition-ddl table)))
    (require-ordinary-table table "ALTER TABLE")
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
       (let ((attnums (resolve-attnums table (getf ast :columns)))
             (include (resolve-attnums table (getf ast :include))))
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
                                (let ((column (aref (pg-class-columns table) (1- attnum))))
                                  (list column (pg-column-notnull column)
                                        (pg-column-not-null-constraint column))))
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
                          (t (generate-unique-index-name db name table (append attnums include) reserved-names))))
                  (idx nil))
             (with-error-cleanup
                 (e (unless (or *catalog-save-error-after-durable-p*
                                (> *catalog-durable-generation* durable-generation))
                      (when idx
                        (drop-index* db (pg-index-name idx)))
                      (dolist (entry previous-notnull)
                        (destructuring-bind (column required-p identity) entry
                          (setf (pg-column-notnull column) required-p
                                (pg-column-not-null-constraint column) identity)))))
               (when primary
                 (dolist (attnum attnums)
                   (catalog-set-column-not-null
                    table (aref (pg-class-columns table) (1- attnum)) t nil nil db)))
               (setf idx (create-index* db index-name table attnums
                                        :unique t :primary primary :constraint t :include-columns include
                                        :nulls-not-distinct (getf ast :nulls-not-distinct)))
               (build-unique-index idx table (pg-index-name idx))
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
    (check-language-usage :plpgsql)
    (compile-do-source source)))

(defun role-change-statement-p (ast)
  "Recognize utilities staged by the cluster-wide role transaction."
  (member (getf ast :type)
          '(:create-role :alter-role :grant-role-function :grant-role-membership :revoke-role-membership)))

(defun exec-role-change (stream ast)
  (when (backend-transaction-read-only-p)
    (ereport "25006" "cannot change roles in a read-only transaction"))
  (unless (string= (backend-startup-user *backend*) "postgres")
    (ereport "42501" "permission denied to change roles"))
  (when (or (backend-xid *backend*) (backend-final-ddl-committed-p *backend*)
            (catalog-transaction-has-changes-p (backend-catalog-transaction *backend*)))
    (ereport "0A000" "role changes cannot share a transaction with data or other catalog changes"))
  (if (member (getf ast :type) '(:grant-role-membership :revoke-role-membership))
      (let ((revoke-p (eq (getf ast :type) :revoke-role-membership)))
        (dolist (unchanged (stage-role-membership-change *backend* ast))
          (destructuring-bind (member role) unchanged
            (send-notice stream
                         (format nil "role \"~a\" has ~a been granted membership in role \"~a\" by role \"postgres\""
                                 member (if revoke-p "not" "already") role)
                         (if revoke-p "WARNING" "NOTICE") (if revoke-p "01000" "00000")))))
      (stage-catalog-role-change *backend* ast))
  (send-command-complete stream (ecase (getf ast :type)
                                  (:create-role "CREATE ROLE")
                                  (:alter-role "ALTER ROLE")
                                  (:grant-role-function "GRANT")
                                  (:grant-role-membership "GRANT ROLE")
                                  (:revoke-role-membership "REVOKE ROLE"))))
