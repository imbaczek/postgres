;;;; Language metadata and role-based privilege checks.

(in-package #:pg)

(defparameter +sql-language-catalog+
  '((:internal 12 "internal" nil nil 0 0 2246 "built-in functions")
    (:c 13 "c" nil nil 0 0 2247 "dynamically-loaded C functions")
    (:sql 14 "sql" nil t 0 0 2248 "SQL-language functions")
    (:plpgsql 15995 "plpgsql" t t 15996 15997 15998 "PL/pgSQL procedural language"))
  "Catalog identities for routine languages. PL/pgSQL uses a reserved virtual
OID because pg-lisp provides it directly without installing an extension.")

(defun sql-routine-language-oid (language)
  (second (or (assoc language +sql-language-catalog+)
              (error "Unknown routine language ~s" language))))

(defun sql-language-entry (identity)
  (if (stringp identity)
      (find identity +sql-language-catalog+ :key #'third :test #'string=)
      (find identity +sql-language-catalog+ :key #'second)))

(defun sql-language-acl (oid &optional (database (and *backend* *catalog* (current-database)))
                               (committed (and database (database-language-acls database))))
  "Read the explicitly stored ACL through the current catalog transaction."
  (when committed
    (let ((transaction (and *backend* (backend-catalog-transaction *backend*))))
      (if (and transaction (eq (catalog-transaction-database transaction) database))
          (catalog-transaction-lookup transaction :language-acl oid committed)
          (gethash oid committed)))))

(defun sql-language-acl-or-default (oid &optional (stored-acl (sql-language-acl oid)))
  "Return the effective ACL, reusing a previously read stored ACL when supplied."
  (or stored-acl (sql-acldefault (char-code #\l) +bootstrap-role-oid+)))

(defun sql-language-rows ()
  (let* ((database (and *backend* *catalog* (current-database)))
         (committed (and database (database-language-acls database))))
    (loop for (nil oid name procedural-p trusted-p handler inline validator) in +sql-language-catalog+
          collect (vector oid name +bootstrap-role-oid+ procedural-p trusted-p handler inline validator
                          (or (sql-language-acl oid database committed) +null+)))))

(defun sql-role-specifier-name (specifier)
  "Resolve SQL identity keywords without treating quoted role names as keywords."
  (case specifier
    (:current-role (current-user-name))
    (:session-role (backend-startup-user *backend*))
    (otherwise specifier)))

(defun sql-privilege-role-identity (identity &optional public-p)
  "Resolve a role name or OID. Accept the PUBLIC pseudo-role when PUBLIC-P is true."
  (when (and public-p (equal identity "public"))
    (return-from sql-privilege-role-identity (values 0 nil)))
  (let ((role (with-write-lock
                (if (stringp identity)
                    (find identity (sql-visible-roles) :key #'pg-role-name :test #'string=)
                    (find identity (sql-visible-roles) :key #'pg-role-oid)))))
    (when (and (stringp identity) (null role))
      (ereport "42704" "role \"~a\" does not exist" identity))
    (values (if role (pg-role-oid role) identity)
            (and role (pg-role-superuser-p role)))))

(defparameter +sql-table-privileges+ (sql-acl-rights-mask (third (assoc #\r +sql-default-acl-rights+))))
(defun table-privilege-p (table roles privileges &optional (grant-options 0))
  "Test for any requested right or grant option using one inheritance closure.
Only the implicit ACL grants all ordinary rights to the owner. Its grant
options remain implicit even if it has given up a regular privilege."
  (let ((owner-p (find (pg-class-owner table) roles))
        (acl (pg-class-acl table)))
    (or (and owner-p (plusp grant-options))
        (and (find +pg-maintain-role-oid+ roles) (logtest privileges +sql-maintain-privilege+))
        (and (find +pg-read-all-data-role-oid+ roles) (logtest privileges (sql-acl-rights-mask "r")))
        (and (find +pg-write-all-data-role-oid+ roles) (logtest privileges (sql-acl-rights-mask "awd")))
        (if acl
            (loop for item across (sql-array-elements acl)
                  for grantee = (sql-aclitem-grantee item)
                    thereis (and (or (zerop grantee) (find grantee roles))
                                 (or (logtest privileges (sql-aclitem-privileges item))
                                     (logtest grant-options (sql-aclitem-grant-options item)))))
            (and owner-p (plusp privileges))))))

(defun sql-language-privilege-p (oid role usage-p grant-option-p)
  "Check requested rights against one ACL and the viewer's inherited roles."
  (let ((right (sql-acl-rights-mask "U"))
        (memberships (sql-role-memberships)))
    (flet ((has-role (grantee)
             (or (eql role grantee)
                 (and role (sql-role-membership-p role grantee :usage memberships)))))
      (or (and grant-option-p (has-role +bootstrap-role-oid+))
          (some (lambda (item)
                  (let ((grantee (sql-aclitem-grantee item)))
                    (and (or (zerop grantee) (has-role grantee))
                         (or (and usage-p (logtest right (sql-aclitem-privileges item)))
                             (and grant-option-p (logtest right (sql-aclitem-grant-options item)))))))
                (sql-array-elements (sql-language-acl-or-default oid)))))))

(defun check-language-usage (language)
  "Require USAGE when creating a routine or executing an inline body."
  (multiple-value-bind (role superuser-p) (sql-current-role-identity)
    (unless (or superuser-p (sql-language-privilege-p (sql-routine-language-oid language) role t nil))
      (ereport "42501" "permission denied for language ~a"
               (third (assoc language +sql-language-catalog+))))))

(defmacro with-privilege-role ((oid superuser-p role &optional public-p) &body body)
  "Bind OID and SUPERUSER-P from ROLE if provided, or from the current session role.
When PUBLIC-P is true, accept the PUBLIC pseudo-role."
  (let ((role-var (gensym "ROLE")))
    `(let ((,role-var ,role))
       (multiple-value-bind (,oid ,superuser-p)
           (if ,role-var
               (sql-privilege-role-identity ,role-var ,public-p)
               (sql-current-role-identity))
         ,@body))))

(defun map-sql-privilege-clauses (privileges handler)
  "Invoke HANDLER on each privilege string; reject unrecognized values with 22023."
  (map-sql-privileges
   privileges
   (lambda (privilege)
     (unless (funcall handler privilege)
       (ereport "22023" "unrecognized privilege type: \"~a\"" privilege)))))

(defun sql-has-language-privilege (identity privileges &optional role)
  "Check C's language ACL for a subject or the current user."
  (with-privilege-role (oid superuser-p role t)
    (let ((language (sql-language-entry identity))
          (usage-p nil)
          (grant-option-p nil))
      (when (and (null language) (stringp identity))
        (ereport "42704" "language \"~a\" does not exist" identity))
      (map-sql-privilege-clauses
       privileges
       (lambda (privilege)
         (cond ((string-equal privilege "USAGE") (setf usage-p t) t)
               ((string-equal privilege "USAGE WITH GRANT OPTION") (setf grant-option-p t) t))))
      (if (or language superuser-p)
          (and (or usage-p grant-option-p)
               (or superuser-p (sql-language-privilege-p (second language) oid usage-p grant-option-p)))
          +null+))))

(defun sql-has-database-privilege (identity privileges &optional role)
  "Check PostgreSQL's implicit database ACL for a subject or the current user."
  (with-privilege-role (oid superuser-p role t)
    (let ((database (with-write-lock (sql-find-database identity)))
          (all-p (or superuser-p (eql oid +bootstrap-role-oid+)))
          (granted-p nil))
      (when (and (null database) (stringp identity))
        (ereport "3D000" "database \"~a\" does not exist" identity))
      (map-sql-privilege-clauses
       privileges
       (lambda (privilege)
         (cond
           ((string-equal privilege "CONNECT") (setf granted-p t) t)
           ((member privilege '("TEMP" "TEMPORARY") :test #'string-equal)
            (when (or all-p (and database (not (database-template-p database))))
              (setf granted-p t))
            t)
           ((member privilege '("CREATE" "CREATE WITH GRANT OPTION"
                                "CONNECT WITH GRANT OPTION" "TEMP WITH GRANT OPTION"
                                "TEMPORARY WITH GRANT OPTION") :test #'string-equal)
            (when all-p (setf granted-p t)) t))))
      ;; The superuser bypass in PostgreSQL precedes the OID existence check.
      (if (or database superuser-p) granted-p +null+))))

(defun sql-role-has-language-privilege (role language privileges)
  (sql-has-language-privilege language privileges role))

(defun sql-role-has-database-privilege (role database privileges)
  (sql-has-database-privilege database privileges role))

(defun sql-has-role (identity privileges &optional role)
  "Check role privileges for a subject or the current user."
  (with-privilege-role (oid superuser-p role)
    (let ((target (if (stringp identity) (sql-privilege-role-identity identity) identity))
          (granted-p nil))
      (map-sql-privilege-clauses
       privileges
       (lambda (privilege)
         (cond
           ((member privilege '("USAGE" "MEMBER" "SET") :test #'string-equal)
            (let ((mode (cond ((string-equal privilege "USAGE") :usage)
                              ((string-equal privilege "SET") :set)
                              (t :member))))
              (when (or superuser-p (eql oid target) (sql-role-membership-p oid target mode))
                (setf granted-p t)))
            t)
           ((member privilege '("USAGE WITH GRANT OPTION" "USAGE WITH ADMIN OPTION"
                                "MEMBER WITH GRANT OPTION" "MEMBER WITH ADMIN OPTION"
                                "SET WITH GRANT OPTION" "SET WITH ADMIN OPTION")
                    :test #'string-equal)
            (when (or superuser-p (and (not (eql oid target))
                                       (sql-role-membership-p oid target :admin)))
              (setf granted-p t))
            t))))
      granted-p)))

(defun sql-role-has-role (subject target privileges)
  (sql-has-role target privileges subject))
