;;;; Filenodes and database, relation and index size functions.

(in-package #:pg)

(defun sql-storage-nodes-size (nodes)
  "Measure the persisted main and visibility-map forks of each storage node."
  (loop for node in nodes
        do (check-for-interrupts)
        sum (+ (smgr-relation-file-size node :main)
               (smgr-relation-file-size node :visibility))))

(defun sql-relation-size-nodes (oid include-indexes-p)
  "Resolve OID to its storage, attached indexes if requested, and presence."
  (declare (ftype function catalog-relation-storage-nodes))
  (let ((relation (or (find-table-by-oid oid) (find-index-by-oid oid)))
        (database (current-database)))
    (when relation
      (return-from sql-relation-size-nodes
        (values (catalog-relation-storage-nodes relation)
                (when (and include-indexes-p (pg-class-p relation))
                  (remove nil (mapcar #'pg-index-relfilenode (table-indexes relation))))
                t)))
    (catalog-map-visible-relations
     (lambda (name table)
       (declare (ignore name))
       (let ((toast (pg-class-toast table)))
         (when toast
           (cond ((= oid (pg-toast-oid toast))
                  (return-from sql-relation-size-nodes
                    (values (list (pg-toast-relfilenode toast))
                            (when include-indexes-p (list (pg-toast-index-relfilenode toast)))
                            t)))
                 ((= oid (pg-toast-index-oid toast))
                  (return-from sql-relation-size-nodes
                    (values (list (pg-toast-index-relfilenode toast)) nil t)))))))
     database :table)
    ;; These catalog rows have no physical relation fork in pg-lisp.
    (values nil nil
            (or (find oid +sql-system-relations+ :key #'sql-system-relation-descriptor-oid)
                (loop for sequence being the hash-values of (catalog-visible-sequences database)
                        thereis (= oid (pg-sequence-oid sequence)))))))

(defun sql-measure-relation-size (oid mode &optional (fork-name "main"))
  "Measure a visible relation's persisted forks before its storage can be replaced."
  (with-write-lock
    (multiple-value-bind (table-nodes index-nodes found-p)
        (sql-relation-size-nodes oid (member mode '(:indexes :total)))
      (when found-p (accept-relation-catalog-changes))
      (if found-p
          (ecase mode
            (:fork
             (let ((fork (cond ((string= fork-name "main") :main)
                               ((string= fork-name "vm") :visibility)
                               ((member fork-name '("fsm" "init") :test #'string=) nil)
                               (t (ereport "22023" "invalid fork name"
                                           :hint "Valid fork names are \"main\", \"fsm\", \"vm\", and \"init\".")))))
               (if (and fork table-nodes)
                   (smgr-relation-file-size (first table-nodes) fork)
                   0)))
            (:table (sql-storage-nodes-size table-nodes))
            (:indexes (sql-storage-nodes-size index-nodes))
            (:total (+ (sql-storage-nodes-size table-nodes)
                       (sql-storage-nodes-size index-nodes))))
          +null+))))

(defun sql-indexes-size (oid)
  (sql-measure-relation-size oid :indexes))

(defun sql-total-relation-size (oid)
  (sql-measure-relation-size oid :total))

(defun sql-relation-size (oid &optional (fork-name "main"))
  "Measure one fork of the addressed relation itself."
  (sql-measure-relation-size oid :fork fork-name))

(defun sql-relation-filenode (oid)
  "Return the live main-fork identity of a relation with physical storage."
  (with-write-lock
    (or (first (sql-relation-size-nodes oid nil)) +null+)))

(defun sql-relation-filepath (oid)
  "Return the main fork's path relative to the data directory."
  (declare (ftype function relation-file-relative-path))
  (let ((filenode (sql-relation-filenode oid)))
    (if (eq filenode +null+) +null+
        (relation-file-relative-path filenode :main))))

(defun sql-filenode-relation (tablespace filenode)
  "Find the visible owner of a physical node in the current database."
  (when (and (plusp filenode)
             (or (zerop tablespace) (= tablespace +sql-default-tablespace-oid+)))
    (with-write-lock
      (let ((database (current-database)))
        (catalog-map-visible-relations
         (lambda (name table)
           (declare (ignore name))
           (when (eql filenode (pg-class-relfilenode table))
             (return-from sql-filenode-relation (pg-class-oid table)))
           (let ((toast (pg-class-toast table)))
             (when toast
               (cond ((eql filenode (pg-toast-relfilenode toast))
                      (return-from sql-filenode-relation (pg-toast-oid toast)))
                     ((eql filenode (pg-toast-index-relfilenode toast))
                      (return-from sql-filenode-relation (pg-toast-index-oid toast)))))))
         database :table)
        (catalog-map-visible-relations
         (lambda (name index)
           (declare (ignore name))
           (when (eql filenode (pg-index-relfilenode index))
             (return-from sql-filenode-relation (pg-index-oid index))))
         database :index))))
  +null+)

(defun sql-table-size (oid)
  (sql-measure-relation-size oid :table))

(defun sql-database-size (identity)
  "Measure the committed relation forks owned by one database.
Relation files share base/ across databases, so use catalog ownership to exclude
shared cluster files and other databases. An empty database has zero bytes."
  (declare (ftype function catalog-relation-storage-nodes))
  (let ((nodes
          (with-write-lock
            (let ((database (or (sql-find-database identity)
                                (if (stringp identity)
                                    (ereport "3D000" "database ~s does not exist" identity)
                                    (ereport "42704" "database with OID ~d does not exist" identity)))))
              (delete-duplicates
               (loop for relations in (list (database-tables database) (database-indexes database))
                     nconc (loop for relation being the hash-values in relations
                                 nconc (catalog-relation-storage-nodes relation)))
               :test #'eql)))))
    (sql-storage-nodes-size nodes)))
