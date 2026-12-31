;;;; Stage role and membership edits and publish the role-only transaction.

(in-package #:pg)

(defun catalog-role-change (name existing options create-p &key oid bootstrap-verifier)
  "Build a role change without modifying the committed role or catalog."
  (when (and create-p existing)
    (ereport "42710" "role ~s already exists" name))
  (unless (or create-p existing)
    (ereport "42704" "role ~s does not exist" name))
  (when (or (not (<= 1 (length (string->bytes name)) 63))
            (find-if (lambda (character)
                       (member (char-code character) '(0 10 13))) name))
    (ereport "42602" "invalid role name"))
  (when (and (string= name "postgres") (equal (assoc :superuser options) '(:superuser)))
    (ereport "0A000" "the bootstrap postgres role must remain a superuser"))
  (when (and (string= name "postgres") (equal (assoc :login options) '(:login)))
    (ereport "0A000" "the bootstrap postgres role must retain LOGIN"))
  (let ((candidate (if existing (copy-pg-role existing) (make-pg-role :name name :oid oid))))
    (when bootstrap-verifier
      (setf (pg-role-verifier candidate) bootstrap-verifier))
    (loop for (attribute . value) in options
          do (ecase attribute
               (:login (setf (pg-role-login-p candidate) value))
               (:superuser (setf (pg-role-superuser-p candidate) value))
               (:replication (setf (pg-role-replication-p candidate) value))
               (:inherit (setf (pg-role-inherit-p candidate) value))
               (:native-rewind (setf (pg-role-native-rewind-p candidate) value))
               (:grant-function (pushnew value (pg-role-function-grants candidate)))
               (:password (setf (pg-role-verifier candidate)
                                (and value (scram-build-role-verifier value))))))
    candidate))

(defun catalog-prepare-role-changes (catalog changes)
  "Return a replacement role table after checking the committed inputs to CHANGES.
Each change holds the name, original committed role object (or NIL), and its
replacement. The caller holds the catalog writer lock through publication."
  (let ((previous (catalog-roles catalog))
        (next (make-hash-table :test #'equal)))
    (maphash (lambda (name role) (setf (gethash name next) role)) previous)
    (dolist (change changes)
      (destructuring-bind (name expected replacement) change
        (unless (eq expected (gethash name previous))
          (ereport "40001" "role ~s changed concurrently" name))
        (setf (gethash name next) replacement)))
    (let ((memberships (sql-role-memberships (loop for role being the hash-values of next collect role))))
      (dolist (change changes)
        (dolist (entry (pg-role-memberships (third change)))
          (when (sql-role-membership-p (second entry) (third entry) :member memberships)
            (ereport "40001" "role membership changed concurrently")))))
    next))

(defun catalog-role-by-name (name roles)
  (or (find name roles :key #'pg-role-name :test #'string=)
      (ereport "42704" "role \"~a\" does not exist" name)))

(defun replacement-role-membership (old role-id member options revoke-p)
  "Build the replacement row, preserving unmentioned grant options and its OID."
  (when (or (not revoke-p) (and old options))
    (list (if old (first old) (allocate-oid)) role-id (pg-role-oid member) +bootstrap-role-oid+
          (getf options :admin (fifth old))
          (getf options :inherit (if old (sixth old) (pg-role-inherit-p member)))
          (getf options :set (or (null old) (seventh old))))))

(defun stage-role-membership-change (backend ast)
  "Stage role memberships on cloned role records, publishing the statement as one change."
  (with-write-catalog-locks
    (let* ((roles (sql-visible-roles))
           (granted-roles (mapcar (lambda (name) (catalog-role-by-name name roles)) (getf ast :roles)))
           (members (mapcar (lambda (name) (catalog-role-by-name name roles)) (getf ast :members)))
           (changes (copy-tree (backend-role-changes backend)))
           (memberships (sql-role-memberships roles))
           (revoke-p (eq (getf ast :type) :revoke-role-membership))
           (unchanged nil))
      (dolist (member members)
        (let* ((name (pg-role-name member))
               (pending (assoc name changes :test #'string=))
               (candidate (copy-pg-role (if pending (third pending) member))))
          (when (and (< (pg-role-oid member) +first-normal-object-id+)
                     (/= (pg-role-oid member) +bootstrap-role-oid+))
            (ereport "0A000" "cannot change membership of a predefined role"))
          (dolist (granted granted-roles)
            (let* ((role-id (pg-role-oid granted))
                   (member-id (pg-role-oid member))
                   (old (find role-id (pg-role-memberships candidate) :key #'second)))
              (when (and (not revoke-p) (= role-id 6171))
                (ereport "0A000" "role \"pg_database_owner\" cannot have explicit members"))
              (unless (or revoke-p old)
                (when (or (= member-id role-id)
                          (sql-role-membership-p role-id member-id :member memberships))
                  (ereport "0LP01" "role \"~a\" is a member of role \"~a\""
                           (pg-role-name granted) name)))
              (let ((new (replacement-role-membership old role-id candidate (getf ast :options) revoke-p)))
                (cond
                  ((equal new old)
                   (when (or (not revoke-p) (null old))
                     (push (list name (pg-role-name granted)) unchanged)))
                  (t
                   (setf (pg-role-memberships candidate)
                         (remove old (pg-role-memberships candidate) :test #'eq)
                         memberships (remove old memberships :test #'eq))
                   (when new
                     (push new (pg-role-memberships candidate))
                     (push new memberships)))))))
          (unless (equal (pg-role-memberships candidate) (pg-role-memberships member))
            (if pending
                (setf (third pending) candidate)
                (push (list name (gethash name (catalog-roles *catalog*)) candidate) changes)))))
      (setf (backend-role-changes backend) changes)
      (nreverse unchanged))))

(defun stage-catalog-role-change (backend ast)
  "Prepare a role change visible only inside BACKEND's transaction."
  (let* ((specifier (getf ast :name))
         (name (if (eq specifier :session-role) (backend-startup-user backend) specifier))
         (options (getf ast :options))
         (create-p (eq (getf ast :type) :create-role)))
    (when (member (getf ast :type) '(:create-role :alter-role))
      (cond
        ((uiop:string-prefix-p "pg_" name)
         (ereport "42939" "role name \"~a\" is reserved" name :detail
                  (if create-p "Role names starting with \"pg_\" are reserved."
                      "Cannot alter reserved roles.")))
        ((or (string= name "none") (and create-p (string= name "public")))
         (ereport "42939" "role name \"~a\" is reserved" name))))
    (with-write-catalog-locks
      (let ((actor (gethash (backend-startup-user backend) (catalog-roles *catalog*))))
        (when (and actor (not (pg-role-superuser-p actor)))
          (ereport "42501" "permission denied to change roles")))
      (let* ((pending (assoc name (backend-role-changes backend) :test #'string=))
             (committed (gethash name (catalog-roles *catalog*)))
             (bootstrap-p (and (null pending) (null committed) (string= name "postgres")))
             (existing (cond (pending (third pending))
                             (bootstrap-p (catalog-bootstrap-role))
                             (t committed)))
             (verifier (when (and bootstrap-p (not create-p) (not (assoc :password options))
                                  (authentication-entry-exists-p
                                   (pgdata-path "global/pg_bootstrap_scram")))
                         (read-bootstrap-scram-verifier)))
             (candidate (catalog-role-change name existing options create-p
                                             :oid (unless existing (allocate-oid))
                                             :bootstrap-verifier verifier)))
        (if pending
            (setf (third pending) candidate)
            (push (list name committed candidate) (backend-role-changes backend))))))
  (values))

(defun commit-catalog-role-changes (backend)
  "Publish a role-only transaction with the catalog's durable WAL terminal."
  (when (or (backend-xid backend) (backend-final-ddl-committed-p backend))
    (ereport "0A000" "role changes cannot share a transaction with data or other catalog changes"))
  (with-write-catalog-locks
    (let ((actor (gethash (backend-startup-user backend) (catalog-roles *catalog*))))
      (when (and actor (not (pg-role-superuser-p actor)))
        (ereport "42501" "permission denied to change roles")))
    (let* ((live *catalog*)
           (next (catalog-prepare-role-changes live (backend-role-changes backend)))
           (*catalog* (copy-catalog live)))
      (setf (catalog-roles *catalog*) next)
      (sb-sys:without-interrupts
        (unwind-protect
             (save-catalog :final-ddl-p t)
          (when (backend-final-ddl-committed-p backend)
            (setf (catalog-roles live) next)))))))
