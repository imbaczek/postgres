;;;; catalog-table.lisp -- Catalog table creation and relation removal.

(in-package #:pg)

(defun catalog-transaction-create-storage (relfilenode kind &key rewrite-from)
  "Create a newly reserved node in the owning backend's private fork store."
  (let* ((transaction (backend-catalog-transaction *backend*))
         (nodes (catalog-transaction-provisional-nodes transaction))
         (completed nil))
    (when (or (gethash relfilenode nodes)
              (current-relation-replacement relfilenode :main)
              (probe-file (relation-file-path relfilenode)))
      (error "provisional storage already exists for relation ~d" relfilenode))
    (unwind-protect
         (progn
           (transaction-replace-relation relfilenode)
           (etypecase kind
             ((eql :heap) nil)
             ((eql :btree) (btree-init relfilenode))
             (pg-index (initialize-index-storage kind)))
           (sb-sys:without-interrupts
             (when (eq kind :heap)
               (note-maintenance-storage-reset relfilenode :rewrite-from rewrite-from))
             (setf (gethash relfilenode nodes) t
                   completed t)))
      (unless completed
        (discard-transaction-replacements *backend* relfilenode)
        (setf (backend-dirty-relations *backend*)
              (delete relfilenode (backend-dirty-relations *backend*) :test #'eql)))))
  (values))

(defun create-table-toast-storage (table &optional private-p)
  "Create eligible TABLE's owned TOAST heap and index before publishing them.
Until both are initialized and the index is fsynced, this function owns their
cleanup. Once attached, TABLE owns both nodes and catalog save makes that
ownership durable; table rollback or drop handles their eventual removal."
  (when (toast-table-needed-p (pg-class-columns table))
    (let* ((oids (if private-p
                     (with-write-catalog-locks (list (allocate-oid) (allocate-oid)))
                     (list (allocate-oid) (allocate-oid))))
           (heap-oid (first oids))
           (index-oid (second oids))
           (toast (make-pg-toast :oid heap-oid :relfilenode heap-oid
                                 :index-oid index-oid :index-relfilenode index-oid
                                 :relfrozenxid (oldest-xmin)))
           (completed nil))
      (when private-p
        (catalog-transaction-create-storage heap-oid :heap)
        (catalog-transaction-create-storage index-oid :btree)
        (return-from create-table-toast-storage (setf (pg-class-toast table) toast)))
      (unwind-protect
           (progn
             (smgr-create heap-oid)
             (btree-init index-oid)
             (wal-commit-maintenance)
             (smgr-fsync index-oid)
             (setf (pg-class-toast table) toast
                   completed t))
        (unless completed
          (ignore-errors (wal-discard-relation-pages (list heap-oid index-oid)))
          (ignore-errors (smgr-forget heap-oid :delete t))
          (ignore-errors (smgr-forget index-oid :delete t)))))))

(defun assign-foreign-key-trigger-oids (constraint)
  "Allocate identities for a new constraint's four referential hooks under the catalog lock."
  (setf (pg-foreign-key-trigger-oids constraint)
        (loop repeat 4 collect (allocate-oid)))
  constraint)

(defun catalog-not-null-constraint-name (table-name column-name suffix)
  "Fit the generated constraint name in NAMEDATALEN-1 UTF-8 bytes."
  (let* ((label (if (zerop suffix) "not_null" (format nil "not_null~d" suffix)))
         (available (- 63 2 (length label)))
         (table-bytes (length (string->bytes table-name)))
         (column-bytes (length (string->bytes column-name))))
    (loop while (> (+ table-bytes column-bytes) available)
          do (if (> table-bytes column-bytes) (decf table-bytes) (decf column-bytes)))
    (format nil "~a_~a_~a"
            (sql-name-input table-name table-bytes)
            (sql-name-input column-name column-bytes) label)))

(defun catalog-set-column-not-null (table column required-p &optional name reserved-names
                                                              (database (and *backend* (current-database))))
  "Keep the column's enforcement flag and durable constraint identity in sync."
  (setf (pg-column-notnull column) required-p)
  (cond
    ((not required-p) (setf (pg-column-not-null-constraint column) nil))
    ((not (pg-column-not-null-constraint column))
     (let* ((used (lambda (candidate)
                    (or (some (lambda (peer)
                                (equal candidate (getf (pg-column-not-null-constraint peer) :name)))
                              (pg-class-columns table))
                        (find candidate (pg-class-checks table)
                              :key (lambda (check) (getf check :name)) :test #'equal)
                        (find candidate (pg-class-foreign-keys table)
                              :key #'pg-foreign-key-name :test #'equal)
                        (and (or database (and *backend* (backend-catalog-transaction *backend*)))
                             (some (lambda (index)
                                     (and (pg-index-constraint-p index)
                                          (equal candidate (pg-index-name index))))
                                   (table-indexes table database))))))
            (chosen (or name
                        (loop for suffix from 0
                              for candidate = (catalog-not-null-constraint-name
                                               (pg-class-name table) (pg-column-name column) suffix)
                              unless (or (member candidate reserved-names :test #'equal)
                                         (funcall used candidate))
                                return candidate))))
       (when (funcall used chosen)
         (ereport "42710" "constraint ~s already exists" chosen))
       (setf (pg-column-not-null-constraint column)
             (list :oid (allocate-oid) :name chosen)))))
  column)

(defun column-definition-collation-oid (definition)
  "Resolve explicit COLLATE clauses. NIL selects the type default."
  (when (getf definition :collation)
    (destructuring-bind (name schema) (getf definition :collation)
      (let ((oid (resolve-sql-collation name schema))
            (type (getf definition :type)))
        (when (zerop (sql-type-collation-oid type))
          (ereport "42804" "collations are not supported by type ~a"
                   (sql-format-type-name type -1)))
        oid))))

(defun catalog-row-array-name (database relation-name &optional reserved-name
                                                        (transaction (and *backend* (backend-catalog-transaction *backend*))))
  "Choose an unoccupied public array type name, clipping the base before its suffix."
  (flet ((occupied-p (candidate)
           (when (or (equal candidate relation-name) (equal candidate reserved-name))
             (return-from occupied-p t))
           (catalog-map-visible-relations
            (lambda (name table)
              (when (or (equal name candidate)
                        (equal (pg-class-row-array-name table) candidate))
                (return-from occupied-p t)))
            database :table nil transaction)
           nil))
    (loop for index from 0
          for suffix = (if (zerop index) "" (format nil "_~d" index))
          for candidate = (concatenate 'string "_" (sql-name-input relation-name (- 62 (length suffix))) suffix)
          unless (occupied-p candidate) return candidate)))

(defun catalog-row-array-relation (database array-name &optional (transaction (and *backend* (backend-catalog-transaction *backend*))))
  "Find the transaction-visible relation that owns ARRAY-NAME."
  (catalog-map-visible-relations
   (lambda (name table)
     (declare (ignore name))
     (when (equal (pg-class-row-array-name table) array-name)
       (return-from catalog-row-array-relation table)))
   database :table nil transaction)
  nil)

(defun displace-catalog-row-array-name (database relation-name &optional (transaction (and *backend* (backend-catalog-transaction *backend*))))
  "Return a detached definition when RELATION-NAME claims an existing array's name."
  (let ((owner (catalog-row-array-relation database relation-name transaction)))
    (when owner
      (let ((replacement (copy-pg-class owner)))
        (setf (pg-class-row-array-name replacement)
              (catalog-row-array-name database relation-name nil transaction))
        replacement))))

(defun check-table-column-name (name)
  "Reserve the system column exposed by heap scans. Views build their
own output columns and can use this name."
  (when (string= name "tableoid")
    (ereport "42701" "column name ~s conflicts with a system column name" name)))

(defun make-table-definition (database name columns &optional autovacuum-options reserved-names)
  "Reserve a table identity and build its metadata before creating storage."
  (dolist (definition columns)
    (check-table-column-name (getf definition :name))
    (let ((sequence (getf definition :default-sequence-name)))
      (when sequence
        (unless (gethash sequence (database-sequences database))
          (ereport "42P01" "sequence ~s does not exist" sequence))
        (unless (member (getf definition :type) '(:int4 :int8))
          (ereport "42804" "sequence default requires an integer column")))))
  (let* ((oid (allocate-oid))
         (table (make-pg-class
                 :oid oid :row-type-oid (allocate-oid) :row-array-type-oid (allocate-oid)
                 :row-array-name (catalog-row-array-name database name)
                 :name name :relfilenode oid :relfrozenxid (oldest-xmin)
                 :autovacuum-options autovacuum-options
                 :columns (coerce
                           (loop for definition in columns for attnum from 1
                                 collect (make-pg-column
                                          :name (getf definition :name)
                                          :type (getf definition :type)
                                          :typmod (getf definition :typmod)
                                          :attnum attnum
                                          :collation-oid (column-definition-collation-oid definition)
                                          :notnull (getf definition :notnull)
                                          :default-sequence-name (getf definition :default-sequence-name)))
                           'vector))))
    (loop for definition in columns
          for column across (pg-class-columns table)
          when (pg-column-notnull column)
            do (let ((name (getf definition :notnull-name)))
                 (when (and name (> (count name reserved-names :test #'equal) 1))
                   (ereport "42710" "constraint ~s already exists" name))
                 (catalog-set-column-not-null table column t name reserved-names database)))
    table))

(defun create-table* (db name columns &optional reserved-names autovacuum-options
                                        (not-null-reserved-names reserved-names))
  "COLUMNS is a list of plists with :name :type :typmod :notnull :primary,
:unique, and :nulls-not-distinct. Returns the new pg-class."
  (check-new-relation-name db name)
  (let* ((class (make-table-definition db name columns autovacuum-options not-null-reserved-names))
         (cols (pg-class-columns class))
         (displaced (displace-catalog-row-array-name db name)))
    (when displaced
      (setf (pg-class-row-array-name class)
            (catalog-row-array-name db name (pg-class-row-array-name displaced))))
    (setf (gethash name (database-tables db)) class)
    (handler-case
        (progn
          (smgr-create (pg-class-relfilenode class))
          (create-table-toast-storage class)
          ;; Per-column PRIMARY KEY / UNIQUE.
          (loop for def in columns
                for col across cols
                do (cond
                     ((getf def :primary)
                      (catalog-set-column-not-null class col t)
                      (setf (pg-index-valid-p
                             (create-index*
                              db
                              (or (getf def :primary-name)
                                  (generate-index-name db name "pkey" reserved-names))
                              class (list (pg-column-attnum col))
                              :unique t :primary t :constraint t))
                            t))
                     ((getf def :unique)
                      (setf (pg-index-valid-p
                             (create-index*
                              db
                              (or (getf def :unique-name)
                                  (generate-index-name db name
                                                       (format nil "~a_key" (pg-column-name col))
                                                       reserved-names))
                              class (list (pg-column-attnum col))
                              :unique t
                              :constraint t
                              :nulls-not-distinct
                              (getf def :nulls-not-distinct)))
                            t))))
          (when displaced
            (setf (pg-class-row-array-name (gethash (pg-class-name displaced) (database-tables db)))
                  (pg-class-row-array-name displaced)))
          class)
      (error (e)
        ;; A column constraint can fail after the table and earlier indexes
        ;; have been installed.  Roll all of them back as one CREATE TABLE.
        (when (eq class (gethash name (database-tables db)))
          (drop-table* db name))
        (error e)))))

(defun drop-table* (db name)
  "Remove NAME and its owned metadata, deferring physical relation deletion.
The owned TOAST heap and its index are deleted with the table, just as the
internal dependency registered by PostgreSQL's create_toast_table makes the
TOAST relation follow its parent.  Deferred deletion lets the surrounding WAL
and catalog durability machinery handle commit or rollback."
  (let ((class (gethash name (database-tables db))))
    (unless class
      (ereport "42P01" "table \"~a\" does not exist" name))
    (dolist (oid (pg-class-indexes class))
      (let ((idx (find-index-by-oid oid)))
        (when idx
          (remhash (pg-index-name idx) (database-indexes db))
          (wal-defer-relation-delete (pg-index-relfilenode idx)))))
    (maphash
     (lambda (publication-name publication)
       (declare (ignore publication-name))
       (unless (pg-publication-all-tables-p publication)
         (let ((remaining
                 (remove name (pg-publication-tables publication)
                         :key (lambda (entry) (getf entry :name))
                         :test #'string=)))
           (unless (= (length remaining)
                      (length (pg-publication-tables publication)))
             (setf (pg-publication-tables publication) remaining)
             (incf (pg-publication-generation publication))))))
     (database-publications db))
    (let ((toast (pg-class-toast class)))
      (when toast
        (wal-defer-relation-delete (pg-toast-relfilenode toast))
        (wal-defer-relation-delete (pg-toast-index-relfilenode toast))))
    (remhash name (database-tables db))
    (wal-defer-relation-delete (pg-class-relfilenode class))
    (values)))

(defun drop-index* (db name)
  (let ((idx (gethash name (database-indexes db))))
    (unless idx
      (ereport "42704" "index \"~a\" does not exist" name))
    (remhash name (database-indexes db))
    (let ((class (loop for c being the hash-values of (database-tables db)
                       when (= (pg-class-oid c) (pg-index-table-oid idx))
                         return c)))
      (when class
        (setf (pg-class-indexes class)
              (delete (pg-index-oid idx) (pg-class-indexes class)))))
    (wal-defer-relation-delete (pg-index-relfilenode idx))
    (values)))
