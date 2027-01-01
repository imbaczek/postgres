;;;; Read-only information_schema relations over transaction-visible pg-lisp catalogs.

(in-package #:pg)

(defun information-yes-no (flag)
  (if flag "YES" "NO"))

(defun information-role-access ()
  "Resolve the current role once per projection under the catalog lock.
Use the transaction's membership overlay. The maintenance login gate is
independent and does not by itself grant access to data or definitions."
  (multiple-value-bind (user superuser-p) (sql-current-role-identity)
    (cond (superuser-p :all)
          (user (sql-inherited-role-oids user (sql-role-memberships))))))

(defun information-has-role-p (access role-oid)
  (or (eq access :all) (find role-oid access)))

(defparameter +information-table-rights+ (sql-acl-rights-mask "arwdDxt"))
(defparameter +information-column-rights+ (sql-acl-rights-mask "arwx"))
(defparameter +information-write-rights+ (sql-acl-rights-mask "awdDxt"))

(defun information-global-data-access-p (access)
  "Both predefined data roles imply USAGE on all schemas and cover
sequences. They differ for relations with revoked PUBLIC read access."
  (or (information-has-role-p access +pg-read-all-data-role-oid+)
      (information-has-role-p access +pg-write-all-data-role-oid+)))

(defun information-table-access-p (access table rights)
  "Match the ownership or privilege tests in information_schema.sql.
There are no independent column grants in the native catalog."
  (or (information-has-role-p access (pg-class-owner table))
      (and access (table-privilege-p table access rights))))

(defun information-catalog-rows ()
  (list (vector (sql-current-database))))

(defun information-schemata-rows ()
  (with-write-lock
    (let ((access (information-role-access)))
      (loop for row in (sql-namespace-rows)
            for name = (svref row 1)
            for owner = (svref row 2)
            ;; The exposed schemas except pg_toast grant USAGE to PUBLIC.
            when (or (information-has-role-p access owner) (not (string= name "pg_toast"))
                     (information-global-data-access-p access))
              collect (vector (sql-current-database) name (sql-user-name-by-oid owner)
                              +null+ +null+ +null+ +null+)))))

(defun information-enabled-roles-rows ()
  (with-write-lock
    (let ((access (information-role-access)))
      (loop for role in (sql-visible-roles)
            when (information-has-role-p access (pg-role-oid role))
              collect (vector (pg-role-name role))))))

(defun information-collations-rows ()
  (loop for (nil name) in +sql-supported-collations+
        collect (vector (sql-current-database) "pg_catalog" name "NO PAD")))

(defun information-character-sets-rows ()
  ;; sql-database-rows advertises UTF-8 with the C locale for every database.
  (list (vector +null+ +null+ "UTF8" "UCS" "UTF8" (sql-current-database) "pg_catalog" "C")))

(defun information-sequences-rows ()
  "Reflect the bigint sequence definitions, including uncommitted changes.
Native sequences have the bootstrap owner and no individual ACLs or
identity dependencies. Both built-in global data roles cover sequences."
  (with-write-lock
    (let ((access (information-role-access)))
      (when (or (information-has-role-p access +bootstrap-role-oid+)
                (information-global-data-access-p access))
        (loop for sequence being the hash-values of (catalog-visible-sequences (current-database))
              collect (vector (sql-current-database) "public" (pg-sequence-name sequence)
                              "bigint" 64 2 0
                              (write-to-string (pg-sequence-start-value sequence))
                              (write-to-string (pg-sequence-min-value sequence))
                              (write-to-string (pg-sequence-max-value sequence))
                              (write-to-string (pg-sequence-increment sequence))
                              "NO"))))))

(defun map-information-relations (schema relation rights user system)
  "Visit live public relations under catalog exclusion, then immutable
system descriptors outside it. Exact names can use the transaction's
overlay directly. A schema-less probe can match multiple namespaces."
  (declare (dynamic-extent user system))
  (let ((access nil))
    (with-write-lock
      (setf access (information-role-access))
      (when (or (null schema) (equal schema "public"))
        (flet ((visit (name table)
                 (when (information-table-access-p access table rights)
                   (funcall user name table access))))
          (if relation
              (let ((table (lookup-table-by-name relation)))
                (when table (visit relation table)))
              (catalog-map-visible-relations #'visit (current-database) :table)))))
    (unless (equal schema "public")
      (dolist (entry +sql-system-relations+)
        (let ((name (sql-system-relation-descriptor-name entry)))
          (when (and (or (null schema) (equal schema (sql-system-relation-descriptor-schema entry)))
                     (or (null relation) (equal relation name))
                     ;; Of the installed catalogs, only pg_authid lacks
                     ;; the default PUBLIC grant on the C server.
                     (or (not (equal name "pg_authid"))
                         (information-has-role-p access +bootstrap-role-oid+)
                         (find +pg-read-all-data-role-oid+ access)))
            (funcall system entry)))))))

(defun information-relation-rows (views-only-p schema relation)
  "Expose each visible table, partition and stored view, plus installed
virtual relations. Stored views and system catalogs are read-only here."
  (let ((database (sql-current-database)) (rows nil))
    (flet ((add (schema name view-p writable-p definition)
             (cond ((not views-only-p)
                    (push (vector database schema name (if view-p "VIEW" "BASE TABLE")
                                  +null+ +null+ +null+ +null+ +null+
                                  (information-yes-no writable-p) "NO" +null+)
                          rows))
                   (view-p
                    (push (vector database schema name definition "NONE"
                                  "NO" "NO" "NO" "NO" "NO")
                          rows)))))
      (map-information-relations
       schema relation +information-table-rights+
       (lambda (name table access)
         (let ((view (pg-class-view-definition table)))
           (add "public" name view (not view)
                (if (and views-only-p view (information-has-role-p access (pg-class-owner table)))
                    (view-definition-display-sql table :ordinary-view)
                    +null+))))
       (lambda (entry)
         (add (sql-system-relation-descriptor-schema entry)
              (sql-system-relation-descriptor-name entry)
              (char= (sql-system-relation-descriptor-kind entry) #\v) nil +null+))))
    rows))

(defun information-tables-rows (&optional schema relation)
  (information-relation-rows nil schema relation))

(defun information-views-rows (&optional schema relation)
  (information-relation-rows t schema relation))
