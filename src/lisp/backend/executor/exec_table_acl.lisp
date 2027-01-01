;;;; Change a single relation's owner or MAINTAIN privileges.
(in-package #:pg)

(defun acl-with-new-owner (acl old new)
  "Replace both references to OLD, coalescing any duplicate grantee/grantor
pairs in their first position, as in aclnewowner(). Leave a default ACL implicit."
  (when acl
    (let ((seen (make-hash-table :test #'equal)) (items nil))
      (flet ((remap (role) (if (= role old) new role)))
        (loop for item across (sql-array-elements acl)
              for grantee = (remap (sql-aclitem-grantee item))
              for grantor = (remap (sql-aclitem-grantor item))
              for key = (cons grantee grantor)
              for previous = (gethash key seen)
              do (if previous
                     (setf (sql-aclitem-privileges previous)
                           (logior (sql-aclitem-privileges previous) (sql-aclitem-privileges item))
                           (sql-aclitem-grant-options previous)
                           (logior (sql-aclitem-grant-options previous) (sql-aclitem-grant-options item)))
                     (let ((copy (copy-sql-aclitem item)))
                       (setf (sql-aclitem-grantee copy) grantee
                             (sql-aclitem-grantor copy) grantor
                             (gethash key seen) copy)
                       (push copy items)))))
      (make-catalog-array :aclitem (nreverse items)))))

(defun change-table-acl (table ast grantees explicit-grantor)
  "Bootstrap grants are attributed to the relation owner by default.
An explicit GRANTED BY exercises that grantor's own option."
  (let* ((owner (pg-class-owner table))
         (grantor (or explicit-grantor owner))
         (acl (or (pg-class-acl table) (sql-acldefault (char-code #\r) owner)))
         (right +sql-maintain-privilege+))
    (if (acl-grant-option-p (sql-array-elements acl) grantor owner right)
        (values (merge-object-acl acl grantees owner grantor right (getf ast :revoke-p)
                                  (getf ast :grant-option-p) (getf ast :cascade-p))
                nil)
        (progn
          (unless (or (= grantor +bootstrap-role-oid+)
                      (table-privilege-p table (sql-inherited-role-oids grantor (sql-role-memberships))
                                         +sql-table-privileges+))
            (ereport "42501" "permission denied for table ~a" (pg-class-name table)))
          (values acl t)))))

(defun stage-table-privileges (transaction table ast new-owner grantees grantor)
  "Copy the admitted descriptor after any wait, including its current maintenance fields."
  (let ((owner (pg-class-owner table)) (prior (pg-class-acl table)))
    (multiple-value-bind (acl warn-p)
        (if new-owner
            (if (= new-owner owner) prior (acl-with-new-owner prior owner new-owner))
            (change-table-acl table ast grantees grantor))
      (unless (and (or (null new-owner) (= new-owner owner)) (equalp acl prior))
        (admit-local-catalog-change transaction "relation privilege changes are unsupported during logical capture")
        (let ((copy (copy-pg-class table)))
          (setf (pg-class-owner copy) (or new-owner owner)
                (pg-class-acl copy) acl)
          (incf (pg-class-definition-revision copy))
          (catalog-transaction-stage transaction :table (pg-class-name table) copy
                                     :metadata-change :privileges)))
      warn-p)))

(defun table-privilege-targets (ast)
  "Collect the named relations only. Neither OWNER TO nor GRANT descends
to partitions. Their own indexes and TOAST derive ownership at read time."
  (with-write-lock
    (if (eq (getf ast :type) :table-acl)
        (remove-duplicates (loop for ref in (getf ast :tables)
                                 collect (resolve-table-or-error ref t))
                           :key #'pg-class-oid :from-end t)
        (let ((table (lookup-sql-user-relation (getf ast :table) t)))
          (cond (table (list table))
                ((getf ast :if-exists) nil)
                (t (missing-sql-relation (getf ast :table))))))))

(defun exec-stage-table-privileges (stream ast)
  "Hold the existing transaction gates through publication. A VACUUM that
waits behind the edit must recheck the published owner and grants."
  (unless (eql (sql-current-role-identity) +bootstrap-role-oid+)
    (ereport "42501" "only postgres may change relation privileges"))
  (let* ((transaction (begin-catalog-ddl))
         (targets (table-privilege-targets ast))
         (revoke-p (getf ast :revoke-p))
         (owner-name (sql-role-specifier-name (getf ast :owner)))
         (grantor-name (sql-role-specifier-name (getf ast :grantor)))
         (new-owner (and targets owner-name (sql-privilege-role-identity owner-name)))
         (grantor (and grantor-name (sql-privilege-role-identity grantor-name)))
         (grantees (resolve-acl-grantees ast))
         (warnings nil))
    (unless targets
      (send-notice stream (format nil "relation ~s does not exist, skipping" (getf ast :table))
                   "NOTICE" "00000"))
    (acquire-transaction-relation-locks
     (loop for table in targets
           append (if (pg-class-partitioning table)
                      (partition-ddl-nodes table)
                      (catalog-relation-storage-nodes table))))
    (with-write-catalog-locks
      (dolist (table targets)
        (ensure-current-table table)
        (unless (transaction-held-relation-lock-p (table-admission-node table) *backend*)
          (ereport "40001" "relation storage changed during privilege update"))
        (when new-owner (check-table-not-in-use table "ALTER TABLE"))
        (when (stage-table-privileges transaction table ast new-owner grantees grantor)
          (push (pg-class-name table) warnings))))
    (dolist (name (nreverse warnings))
      (send-notice stream (format nil "no privileges ~a for \"~a\""
                                  (if revoke-p "could be revoked" "were granted") name)
                   "WARNING" (if revoke-p "01006" "01007")))
    (send-command-complete stream (cond (owner-name "ALTER TABLE") (revoke-p "REVOKE") (t "GRANT")))))
