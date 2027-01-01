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

(defparameter +template-database-acl+
  (make-catalog-array :aclitem
                      (list (sql-makeaclitem 0 +bootstrap-role-oid+ "CONNECT" nil)
                            (sql-makeaclitem +bootstrap-role-oid+ +bootstrap-role-oid+
                                             "CREATE,TEMP,CONNECT" nil)))
  "The two protected initdb templates share a fixed, read-only ACL.")

(defun sql-database-rows (&optional name oid)
  "Project installed databases, including initdb's CONNECT-only public
template grant. A name or OID probe constructs at most one candidate."
  (flet ((row (database)
           (let ((template-p (not (null (database-template-p database)))))
             (vector (database-oid database) (database-name database) +bootstrap-role-oid+ 6
                     (char-code #\b) template-p (database-allow-connections-p database) nil -1
                     +sql-default-tablespace-oid+ "C" "C" "C" +null+ +null+
                     (if template-p +template-database-acl+ +null+)))))
    (with-write-lock
      (if (or name oid)
          (let ((db (sql-find-database (or name oid))))
            (when db (list (row db))))
          (loop for db being the hash-values of (catalog-databases *catalog*)
                collect (row db))))))

(defun sql-find-database (identity)
  "Resolve a database by name or OID while the caller holds the catalog lock."
  (let ((databases (catalog-databases *catalog*)))
    (if (stringp identity)
        (gethash identity databases)
        (loop for db being the hash-values in databases
              when (= (database-oid db) identity) return db))))

(defun sql-shared-description-rows ()
  "Descriptions belong to the initial objects, never to a reused name."
  (with-write-lock
    (loop for (oid description) in '((1 "default template for new databases")
                                     (4 "unmodifiable empty database")
                                     (5 "default administrative connection database"))
          when (sql-find-database oid) collect (vector oid 1262 description))))

(defun sql-shared-object-description (oid catalog-name)
  "Look up a description using the same shared catalog rows as SQL scans."
  (let ((catalog (sql-system-relation-definition catalog-name)))
    (or (when catalog
          (let ((class-oid (sql-system-relation-descriptor-oid catalog)))
            (loop for row in (sql-shared-description-rows)
                  when (and (= oid (aref row 0)) (= class-oid (aref row 1)))
                    return (aref row 2))))
        +null+)))
