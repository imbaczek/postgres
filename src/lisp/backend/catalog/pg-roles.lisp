;;;; Role identity, membership and role catalogs.

(in-package #:pg)

(defconstant +pg-read-all-data-role-oid+ 6181)
(defconstant +pg-write-all-data-role-oid+ 6182)

(defconstant +pg-read-all-stats-role-oid+ 3375)

(defconstant +pg-maintain-role-oid+ 6337)

(defconstant +sql-maintain-privilege+ #x4000
  "The MAINTAIN bit in PostgreSQL's ACL mask.")

(defun authentication-committed-role (user)
  (and *catalog* (gethash user (catalog-roles *catalog*))))

(defun catalog-bootstrap-role ()
  (make-pg-role :oid 10 :name "postgres" :login-p t :superuser-p t :replication-p t))

(defun sql-visible-roles (&optional (catalog *catalog*)
                            (changes (and *backend* (backend-role-changes *backend*))))
  "Include predefined identities. Pass NIL for CHANGES to see only committed roles."
  (let ((roles (and catalog (catalog-roles catalog))))
    (append (loop for (oid name) in `((6171 "pg_database_owner")
                                      (,+pg-read-all-data-role-oid+ "pg_read_all_data")
                                      (,+pg-write-all-data-role-oid+ "pg_write_all_data")
                                      (3373 "pg_monitor")
                                      (3374 "pg_read_all_settings")
                                      (,+pg-read-all-stats-role-oid+ "pg_read_all_stats")
                                      (3377 "pg_stat_scan_tables")
                                      (4569 "pg_read_server_files")
                                      (4570 "pg_write_server_files")
                                      (4571 "pg_execute_server_program")
                                      (4200 "pg_signal_backend")
                                      (4544 "pg_checkpoint")
                                      (,+pg-maintain-role-oid+ "pg_maintain")
                                      (4550 "pg_use_reserved_connections")
                                      (6304 "pg_create_subscription")
                                      (6392 "pg_signal_autovacuum_worker"))
                  unless (or (and roles (gethash name roles))
                             (assoc name changes :test #'string=))
                    collect (make-pg-role :oid oid :name name))
            (mapcar #'third changes)
            (when roles
              (loop for role being the hash-values of roles
                    unless (assoc (pg-role-name role) changes :test #'string=)
                      collect role))
            (unless (or (and roles (gethash "postgres" roles))
                        (assoc "postgres" changes :test #'string=))
              (list (catalog-bootstrap-role))))))

(defparameter +bootstrap-role-memberships+
  `((10000 3374 3373 10 nil t t)
    (10001 ,+pg-read-all-stats-role-oid+ 3373 10 nil t t)
    (10002 3377 3373 10 nil t t))
  "OID, role, member, grantor, and ADMIN, INHERIT, and SET flags from pg_auth_members.")

(defun sql-role-memberships (&optional (roles (sql-visible-roles)))
  "Combine bootstrap grants with the grants carried by the visible roles."
  (append +bootstrap-role-memberships+ (mapcan (lambda (role) (copy-list (pg-role-memberships role))) roles)))

(defun sql-role-membership-rows ()
  (mapcar (lambda (entry) (coerce entry 'vector)) (sql-role-memberships)))

(defun sql-role-membership-p (member target mode &optional (memberships (sql-role-memberships)))
  "Follow membership grants allowed by MODE, using one visit per role."
  (let ((pending (list member))
        (visited nil))
    (loop while pending
          for role = (pop pending)
          unless (member role visited)
            do (push role visited)
               (loop for (nil granted grantee nil admin-p inherit-p set-p)
                       in memberships
                     when (and (eql grantee role)
                               (case mode (:usage inherit-p) (:set set-p) (otherwise t)))
                       do (when (and (eql granted target)
                                     (or (not (eq mode :admin)) admin-p))
                            (return-from sql-role-membership-p t))
                          (push granted pending)))
    nil))

(defun sql-inherited-role-oids (role memberships)
  "List roles providing privileges, nearest first and siblings in member-role
index order. Unlike a single membership predicate, a GRANT needs the first
usable grantor. Maintenance can reuse this closure across an entire tree."
  (let ((queue (make-array 8 :adjustable t :fill-pointer 0))
        (seen (make-hash-table :test #'eql))
        (memberships (sort (copy-list memberships) #'< :key #'second)))
    (setf (gethash role seen) t)
    (vector-push-extend role queue)
    (loop for index from 0
          while (< index (length queue))
          do (let ((candidate (aref queue index)))
               (loop for (nil granted grantee nil nil inherit-p) in memberships
                     when (and inherit-p (eql grantee candidate) (not (gethash granted seen)))
                       do (setf (gethash granted seen) t)
                          (vector-push-extend granted queue))))
    queue))

(defun sql-roles-rows ()
  "Project the supported role attributes and C defaults without exposing verifiers."
  (loop for role in (sql-visible-roles)
        for oid = (pg-role-oid role)
        for bootstrap-p = (= oid +bootstrap-role-oid+)
        collect (vector (pg-role-name role) (pg-role-superuser-p role)
                        (pg-role-inherit-p role) bootstrap-p bootstrap-p (pg-role-login-p role)
                        (pg-role-replication-p role) -1 "********"
                        +null+ bootstrap-p +null+ oid)))

(defun sql-authid-rows ()
  "Return role identities without exposing password verifiers."
  (loop for role in (sql-visible-roles)
        collect (vector (pg-role-oid role) (pg-role-name role))))

(defun sql-current-role-identity ()
  (let* ((name (and *backend* (backend-startup-user *backend*)))
         (role (and name (authentication-committed-role name))))
    (values (cond (role (pg-role-oid role))
                  ((equal name "postgres") +bootstrap-role-oid+))
            (if role (pg-role-superuser-p role) (equal name "postgres")))))

(defun current-maintenance-role-closure ()
  "Capture committed maintenance membership under catalog exclusion.
Reuse only before a relation-lock wait; execution rechecks rights afterward."
  (multiple-value-bind (user superuser-p) (sql-current-role-identity)
    (values superuser-p
            (when (and user (not superuser-p))
              (sql-inherited-role-oids
               user (sql-role-memberships (sql-visible-roles *catalog* nil)))))))

(defun maintenance-role-authorized-p (table superuser-p inherited)
  "Apply one captured closure to a table, or test cluster MAINTAIN without one."
  (or superuser-p
      (and inherited
           (if table
               (table-privilege-p table inherited +sql-maintain-privilege+)
               (find +pg-maintain-role-oid+ inherited)))))

(defun role-may-maintain-relations-p (&optional table)
  "Recheck committed membership and the current ACL after admission waits."
  (multiple-value-bind (superuser-p inherited) (current-maintenance-role-closure)
    (maintenance-role-authorized-p table superuser-p inherited)))

(define-condition maintenance-permission-lost (error) ())

(defun check-manual-maintenance-permission (table)
  "Recheck the current descriptor after admission and each maintenance wait."
  (unless (role-may-maintain-relations-p table)
    (error 'maintenance-permission-lost)))

(defun current-user-name ()
  (if *backend* (backend-startup-user *backend*) "postgres"))
