;;;; Immutable ACL edits shared by relation and language grants.
(in-package #:pg)

(defun acl-grant-option-p (items role owner right &optional memberships)
  "Check one grant option. Supplying memberships also admits inherited options."
  (flet ((holds-role-p (target)
           (or (eql role target)
               (and memberships (sql-role-membership-p role target :usage memberships)))))
    (or (holds-role-p owner)
        (some (lambda (item)
                (and (logtest right (sql-aclitem-grant-options item))
                     (holds-role-p (sql-aclitem-grantee item))))
              items))))

(defun change-acl-item (item grantee grantor right revoke-p grant-option-p)
  "Change just RIGHT, preserving unrelated privileges on the same entry.
Return NIL when the last privilege goes away."
  (let* ((old (if item (sql-aclitem-privileges item) 0))
         (options (if item (sql-aclitem-grant-options item) 0))
         (privileges (cond ((not revoke-p) (logior old right))
                           (grant-option-p old)
                           (t (logandc2 old right)))))
    (unless (zerop privileges)
      (make-sql-aclitem :grantee grantee :grantor grantor :privileges privileges
                        :grant-options (cond (revoke-p (logandc2 options right))
                                             (grant-option-p (logior options right))
                                             (t options))))))

(defun revoke-dependent-grants (items grantee owner right cascade-p memberships)
  "Remove rights issued by a role losing its last direct or inherited option."
  (labels ((prune (role)
             (unless (acl-grant-option-p items role owner right memberships)
               (dolist (item items)
                 (when (and (eql role (sql-aclitem-grantor item))
                            (logtest right (sql-aclitem-privileges item)))
                   (unless cascade-p
                     (error 'pg-error :sqlstate "2BP01" :message "dependent privileges exist"
                                      :hint "Use CASCADE to revoke them too."))
                   (let* ((recipient (sql-aclitem-grantee item))
                          (rest (change-acl-item item recipient role right t nil)))
                     (setf items (if rest (substitute rest item items :count 1)
                                     (remove item items :count 1)))
                     (when (logtest right (sql-aclitem-grant-options item))
                       (prune recipient))))))))
    (prune grantee)
    items))

(defun check-grant-option-cycle (items grantee grantor owner right memberships)
  "Check that the grantor's option would survive revocation from the recipient."
  (unless (eql grantor owner)
    (let* ((without-options
               (remove-if (lambda (item)
                            (and (eql grantee (sql-aclitem-grantee item))
                                 (logtest right (sql-aclitem-grant-options item))))
                          items))
           (independent (revoke-dependent-grants without-options grantee owner right t memberships)))
      (unless (acl-grant-option-p independent grantor owner right memberships)
        (ereport "0LP01" "grant options cannot be granted back to your own grantor")))))

(defun merge-object-acl (acl grantees owner grantor right revoke-p grant-option-p cascade-p)
  "Apply one privilege in ACL order. Never modify items shared with a saved catalog."
  (let ((items (coerce (sql-array-elements acl) 'list)))
    (dolist (grantee grantees)
      (when (and (not revoke-p) grant-option-p (not (eql owner grantor)))
        (check-grant-option-cycle items grantee grantor owner right (sql-role-memberships)))
      (let* ((cell (member-if (lambda (item)
                                (and (eql grantee (sql-aclitem-grantee item))
                                     (eql grantor (sql-aclitem-grantor item))))
                              items))
             (item (car cell))
             (updated (change-acl-item item grantee grantor right revoke-p grant-option-p)))
        (cond ((and cell updated) (setf (car cell) updated))
              (cell (setf items (remove item items :count 1)))
              (updated (setf items (nconc items (list updated)))))
        (when (and revoke-p item (logtest right (sql-aclitem-grant-options item)))
          (setf items (revoke-dependent-grants items grantee owner right cascade-p
                                               (sql-role-memberships))))))
    (make-catalog-array :aclitem items)))

(defun resolve-acl-grantees (ast)
  (let ((grantees (loop for role in (getf ast :grantees)
                        collect (if (eq role :public) 0
                                    (sql-privilege-role-identity (sql-role-specifier-name role))))))
    (when (and (not (getf ast :revoke-p)) (getf ast :grant-option-p) (member 0 grantees))
      (ereport "0LP01" "grant options can only be granted to roles"))
    grantees))
