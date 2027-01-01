;;;; Resolve visible relations and columns by name and OID.

(in-package #:pg)

(defun lookup-table-by-name (name &optional database)
  (let ((transaction (backend-catalog-transaction *backend*)))
    (if transaction (catalog-transaction-lookup transaction :table name)
        (gethash name (database-tables (or database (current-database)))))))

(defun lookup-public-relation-by-name (name database)
  "Use the same unqualified pg_class namespace for FROM and regclass.
An index or sequence wins over a later schema even if the caller only
accepts tables. NAME is already parsed, including any quoted dots."
  (or (lookup-table-by-name name database)
      (let ((transaction (backend-catalog-transaction *backend*)))
        (if transaction
            (or (catalog-transaction-lookup transaction :index name)
                (catalog-transaction-lookup transaction :sequence name))
            (or (gethash name (database-indexes database))
                (gethash name (database-sequences database)))))))

(defun lookup-table (name)
  (lookup-table-by-name (strip-schema name)))

(defun ensure-current-table (class)
  "Raise 42P01 when CLASS was dropped or replaced after it was resolved."
  (unless (eq class (lookup-table (pg-class-name class)))
    (ereport "42P01" "relation \"~a\" does not exist" (pg-class-name class)))
  class)

(defun lookup-index (name)
  (let ((name (strip-schema name))
        (transaction (backend-catalog-transaction *backend*)))
    (if transaction (catalog-transaction-lookup transaction :index name)
        (gethash name (database-indexes (current-database))))))

(defun lookup-sequence (name)
  (let ((name (strip-schema name))
        (transaction (and *backend* (backend-catalog-transaction *backend*))))
    (if transaction
        (catalog-transaction-lookup transaction :sequence name)
        (gethash name (database-sequences (current-database))))))

(defun lookup-publication (name)
  (gethash name (database-publications (current-database))))

(defun find-column (class name)
  (loop for col across (pg-class-columns class)
        when (and (not (pg-column-dropped-p col)) (string= (pg-column-name col) name))
          return col))

(defun resolve-column-or-error (table name)
  (let ((col (find-column table name)))
    (unless col
      (ereport "42703" "column \"~a\" does not exist" name))
    col))

(defun resolve-attnums (table names)
  (mapcar (lambda (n)
            (pg-column-attnum (resolve-column-or-error table n)))
          names))

(defun find-index-by-oid (oid &optional db)
  (let ((transaction (and (null db) (backend-catalog-transaction *backend*))))
    (if transaction
        (catalog-transaction-find-by-oid transaction :index oid)
        (loop for idx being the hash-values of (database-indexes (or db (current-database)))
              when (= (pg-index-oid idx) oid)
                return idx))))

(defun find-table-by-oid (oid)
  (let ((transaction (backend-catalog-transaction *backend*)))
    (if transaction
        (catalog-transaction-find-by-oid transaction :table oid)
        (loop for table being the hash-values of (database-tables (current-database))
              when (= (pg-class-oid table) oid)
                return table))))

(defun table-indexes (class &optional db predicate)
  (let ((transaction (and *backend* (null db) (backend-catalog-transaction *backend*))))
    (if transaction
        (catalog-transaction-table-indexes transaction class predicate)
        (loop for oid in (pg-class-indexes class)
              for idx = (find-index-by-oid oid db)
              when (and idx (or (null predicate) (funcall predicate idx)))
                collect idx))))

(defun table-primary-index (table &optional (indexes (table-indexes table)))
  "The default replica identity uses a valid primary key. The private
logical stream can separately elect a different unambiguous unique key."
  (find-if (lambda (index) (and (pg-index-primary-p index) (pg-index-valid-p index))) indexes))

(defun ready-unique-indexes (class)
  (table-indexes class nil (lambda (index)
                             (and (pg-index-ready-p index) (pg-index-unique-p index)))))

(defun catalog-sequence-by-oid (oid sequences)
  (loop for sequence being the hash-values of sequences
        when (= oid (pg-sequence-oid sequence)) return sequence))

(defun sql-visible-sequence-by-oid (oid database)
  (catalog-sequence-by-oid oid (catalog-visible-sequences database)))

(defun find-foreign-key-constraint (table name)
  (find name (pg-class-foreign-keys table) :key #'pg-foreign-key-name :test #'equal))

(defun table-constraint-name-used-p (table name &optional (database (current-database)))
  (or (find name (pg-class-columns table)
            :test #'equal
            :key (lambda (column)
                   (and (not (pg-column-dropped-p column))
                        (getf (pg-column-not-null-constraint column) :name))))
      (find-foreign-key-constraint table name)
      (find name (pg-class-checks table) :key (lambda (check) (getf check :name)) :test #'string=)
      (find name (remove-if-not #'pg-index-constraint-p (table-indexes table database))
            :key #'pg-index-name :test #'string=)))
