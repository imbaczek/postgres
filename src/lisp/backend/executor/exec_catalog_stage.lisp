;;;; exec_catalog_stage.lisp -- Staged catalog DDL, foreign keys, and views.

(in-package #:pg)

(defun column-evolution-ddl-p (ast)
  (and (eq :alter-table (getf ast :type))
       (flet ((supported-action-p (action)
                (member (getf action :action) '(:add-column :drop-column :rename-column :set-not-null :drop-not-null :alter-column-type))))
         (or (supported-action-p ast) (some #'supported-action-p (getf ast :actions))))))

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

(defun stageable-catalog-ddl-p (ast)
  (or (column-evolution-ddl-p ast)
      (foreign-key-add-ddl-p ast)
      (foreign-key-validation-ddl-p ast)
      (and (member (getf ast :type) '(:create-table :drop-table :create-view :drop-view :create-index :drop-index
                                      :create-function :drop-function))
           (not (getf ast :concurrently)))))

(defun staged-catalog-ddl-p (ast)
  (and (stageable-catalog-ddl-p ast)
       (or (member (getf ast :type) '(:create-view :drop-view :create-function :drop-function))
           (and (member (getf ast :type) '(:drop-table :drop-index)) (getf ast :cascade))
           (column-evolution-ddl-p ast) (foreign-key-create-ddl-p ast) (foreign-key-add-ddl-p ast) (foreign-key-validation-ddl-p ast) (backend-explicit *backend*) (backend-implicit-query-block *backend*))))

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

(defun staged-relation-name-in-use-p (transaction name)
  (or (catalog-transaction-lookup transaction :table name)
      (catalog-transaction-lookup transaction :index name)
      (gethash name (database-sequences (catalog-transaction-database transaction)))))

(defun stage-new-table-constraint-indexes (transaction table columns constraints)
  "Create private empty B-trees for a newly staged table's key constraints."
  (let* ((database (catalog-transaction-database transaction))
         (table-name (pg-class-name table))
         (indexes (remove-if-not (lambda (constraint) (member (getf constraint :kind) '(:primary :unique)))
                                 constraints))
         (reserved-names (table-constraint-reserved-names columns constraints))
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
                         (name (or (getf constraint :name)
                                   (if primary
                                       (generate-index-name database table-name "pkey" reserved-names #'name-in-use-p)
                                       (generate-unique-index-name database table-name table attnums
                                                                   reserved-names #'name-in-use-p)))))
                    (check-distinct-constraint-columns table attnums primary)
                    (check-index-definition table attnums)
                    (when (find name (pg-class-checks table)
                                :key (lambda (check) (getf check :name)) :test #'string=)
                      (ereport "42710" "constraint ~s for relation ~s already exists" name table-name))
                    (when (name-in-use-p database name)
                      (ereport "42P07" "relation ~s already exists" name))
                    (when primary
                      (dolist (attnum attnums)
                        (setf (pg-column-notnull (aref (pg-class-columns table) (1- attnum))) t)))
                    (make-index-object (allocate-oid) name table attnums
                                       :unique t :primary primary :constraint t
                                       :nulls-not-distinct (getf constraint :nulls-not-distinct))))))
          (catalog-transaction-create-storage (pg-index-relfilenode index) :btree)
          (setf (pg-index-valid-p index) t)
          (with-write-catalog-locks
            (catalog-transaction-stage transaction :index (pg-index-name index) index)))))))

(defun validate-existing-foreign-key (child parent constraint index)
  "Validate a frozen child heap against the referenced index after both writer gates drain."
  (let ((demand (cons child (pg-foreign-key-columns constraint)))
        (probe (prepare-child-foreign-key-probe constraint parent index))
        (cid (1+ (backend-command-id *backend*))))
    (with-fresh-foreign-key-snapshot (snapshot cid)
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
           (admit-staged-catalog-change transaction)
           (when (catalog-transaction-capture-ddl-p transaction)
             (ereport "0A000" "foreign key DDL is unsupported during logical capture"))
           (setf replacement (copy-pg-class child)
                 constraint (cook-foreign-key child parent definition (allocate-oid))
                 index (find-index-by-oid (pg-foreign-key-referenced-index-oid constraint)))
           (check-supported-foreign-key-options constraint)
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
          (admit-staged-catalog-change transaction)
          (when (catalog-transaction-capture-ddl-p transaction)
            (ereport "0A000" "foreign key DDL is unsupported during logical capture"))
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
                                       :typmod (getf target :typmod))))))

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
                        (pg-column-name old)))))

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
        (multiple-value-bind (prepared query dependencies attribute-dependencies sequence-dependencies)
            (analyze-view-query (getf ast :query))
          (let ((columns (view-output-columns prepared (getf ast :aliases))))
            (when previous (check-view-replacement-columns previous columns))
            (dolist (oid dependencies)
              (let ((relation (catalog-transaction-find-by-oid transaction :table oid)))
                (when relation
                  (catalog-transaction-observe-table transaction relation))))
            (catalog-transaction-stage
             transaction :table name
             (make-pg-class :oid (if previous (pg-class-oid previous) (allocate-oid))
                            :name name :columns columns
                            :view-definition
                            (make-pg-view-definition
                             :query query :source (getf ast :source)
                             :owner (if previous
                                        (pg-view-definition-owner (pg-class-view-definition previous))
                                        (current-user-name))
                             :dependencies dependencies
                             :attribute-dependencies attribute-dependencies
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
        (roots nil))
    (with-write-catalog-locks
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
      (when roots
        (admit-staged-view-ddl transaction)
        (stage-dependent-view-drops transaction roots (getf ast :cascade))
        (dolist (view roots)
          (catalog-transaction-stage transaction :table (pg-class-name view) nil))))
    (send-command-complete stream "DROP VIEW")))
