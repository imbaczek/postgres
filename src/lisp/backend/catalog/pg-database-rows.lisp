;;;; Database and tablespace metadata and shared descriptions.

(in-package #:pg)

(defun sql-tablespace-rows ()
  "Expose the two built-in tablespaces supported by cluster storage."
  (list (vector +sql-default-tablespace-oid+ "pg_default" +bootstrap-role-oid+ +null+ +null+)
        (vector +sql-global-tablespace-oid+ "pg_global" +bootstrap-role-oid+ +null+ +null+)))

(defun sql-tablespace-location (oid)
  "Built-in tablespaces and the current database default have no external location."
  (if (or (zerop oid) (= oid +sql-default-tablespace-oid+) (= oid +sql-global-tablespace-oid+))
      ""
      (ereport "58P01" "could not stat file ~s: No such file or directory"
               (format nil "pg_tblspc/~d" oid))))

(defun sql-tablespace-size (identity)
  "Measure the files in one built-in tablespace using pg-lisp's flat storage layout."
  (let* ((subdirectory
           (if (stringp identity)
               (cond ((string= identity "pg_default") "base/")
                     ((string= identity "pg_global") "global/")
                     (t (ereport "42704" "tablespace ~s does not exist" identity)))
               (cond ((= identity +sql-default-tablespace-oid+) "base/")
                     ((= identity +sql-global-tablespace-oid+) "global/")
                     (t (ereport "42704" "tablespace with OID ~d does not exist" identity)))))
         (directory (uiop:directory-exists-p (pgdata-path subdirectory))))
    (if directory
        (loop for path in (uiop:directory-files directory)
              do (check-for-interrupts)
              sum (handler-case (sb-posix:stat-size (sb-posix:stat (namestring path)))
                    (sb-posix:syscall-error (condition)
                      (if (= (sb-posix:syscall-errno condition) sb-posix:enoent)
                          0
                          (error condition)))))
        +null+)))

(defun sql-database-rows ()
  "Project live database identities and the cluster's fixed UTF-8 metadata."
  (with-write-lock
    (let ((rows nil))
      (maphash (lambda (name database)
                 ;; Databases use the bootstrap owner, built-in collation,
                 ;; and implicit privileges. There is no per-database override.
                 (push (vector (database-oid database) name +bootstrap-role-oid+ 6
                               (char-code #\b) "C" "C" "C" +null+ +null+
                               +sql-default-tablespace-oid+) rows))
               (catalog-databases *catalog*))
      rows)))

(defun sql-find-database (identity)
  "Resolve a database by name or OID while the caller holds the catalog lock."
  (let ((databases (catalog-databases *catalog*)))
    (if (stringp identity)
        (gethash identity databases)
        (loop for db being the hash-values in databases
              when (= (database-oid db) identity) return db))))

(defun sql-shared-description-rows ()
  "Project shared descriptions for the bootstrap objects admitted by this cluster."
  (with-write-lock
    (let ((database (sql-find-database "postgres")))
      (when database
        (list (vector (database-oid database) 1262
                      "default administrative connection database"))))))

(defun sql-shared-object-description (oid catalog-name)
  "Look up a description using the same shared catalog rows as SQL scans."
  (let ((catalog (sql-system-relation-definition catalog-name)))
    (or (when catalog
          (let ((class-oid (sql-system-relation-descriptor-oid catalog)))
            (loop for row in (sql-shared-description-rows)
                  when (and (= oid (aref row 0)) (= class-oid (aref row 1)))
                    return (aref row 2))))
        +null+)))
