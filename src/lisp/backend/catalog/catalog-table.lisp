;;;; catalog-table.lisp -- Catalog table creation and relation removal.

(in-package #:pg)

(defun make-table-definition (database name columns)
  "Reserve a table identity and build its metadata before creating storage."
  (dolist (definition columns)
    (let ((sequence (getf definition :default-sequence-name)))
      (when sequence
        (unless (gethash sequence (database-sequences database))
          (ereport "42P01" "sequence ~s does not exist" sequence))
        (unless (member (getf definition :type) '(:int4 :int8))
          (ereport "42804" "sequence default requires an integer column")))))
  (let ((oid (allocate-oid)))
    (make-pg-class
     :oid oid :name name :relfilenode oid :relfrozenxid (next-full-xid)
     :columns (coerce
               (loop for definition in columns for attnum from 1
                     collect (make-pg-column
                              :name (getf definition :name)
                              :type (getf definition :type)
                              :typmod (getf definition :typmod)
                              :attnum attnum
                              :notnull (getf definition :notnull)
                              :default-sequence-name (getf definition :default-sequence-name)))
               'vector))))

(defun create-table* (db name columns &optional reserved-names)
  "COLUMNS is a list of plists with :name :type :typmod :notnull :primary,
:unique, and :nulls-not-distinct. Returns the new pg-class."
  (check-new-relation-name db name)
  (let* ((class (make-table-definition db name columns))
         (cols (pg-class-columns class)))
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
                      (setf (pg-column-notnull col) t)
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
