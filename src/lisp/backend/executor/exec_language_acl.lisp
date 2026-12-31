;;;; Choose a grantor and stage language privilege changes.

(in-package #:pg)

(defun language-acl-grant-option-p (items role &optional memberships)
  "Check direct USAGE grant options, including inherited options when supplied."
  (let ((usage (sql-acl-rights-mask "U")))
    (flet ((holds-role-p (target)
             (or (eql role target)
                 (and memberships (sql-role-membership-p role target :usage memberships)))))
      (or (holds-role-p +bootstrap-role-oid+)
          (some (lambda (item)
                  (and (logtest usage (sql-aclitem-grant-options item))
                       (holds-role-p (sql-aclitem-grantee item))))
                items)))))

(defun revoke-dependent-language-grants (items grantee cascade-p memberships)
  "Remove grants issued by a role that lost its last inherited USAGE grant option.
An alternate inherited option keeps the role's outgoing grants valid."
  (let ((usage (sql-acl-rights-mask "U")))
    (labels ((prune (role)
               (unless (language-acl-grant-option-p items role memberships)
                 (loop for item = (find role items :key #'sql-aclitem-grantor)
                       while item
                       do (unless cascade-p
                            (error 'pg-error :sqlstate "2BP01"
                                             :message "dependent privileges exist"
                                             :hint "Use CASCADE to revoke them too."))
                          (setf items (remove item items :test #'eq :count 1))
                          (when (logtest usage (sql-aclitem-grant-options item))
                            (prune (sql-aclitem-grantee item)))))))
      (prune grantee)
      items)))

(defun check-language-grant-option-cycle (items grantee grantor memberships)
  "Require the grantor's grant option to survive revocation from the recipient."
  (unless (eql grantor +bootstrap-role-oid+)
    (let* ((without-options
               (remove-if (lambda (item)
                            (and (eql grantee (sql-aclitem-grantee item))
                                 (logtest (sql-acl-rights-mask "U")
                                          (sql-aclitem-grant-options item))))
                          items))
           (independent (revoke-dependent-language-grants without-options grantee t memberships)))
      (unless (language-acl-grant-option-p independent grantor memberships)
        (ereport "0LP01" "grant options cannot be granted back to your own grantor")))))

(defun merge-language-acl (acl grantees revoke-p grant-option-p &key cascade-p (grantor +bootstrap-role-oid+))
  "Apply USAGE grants in existing ACL order, enforcing dependent revocation."
  (let ((items (coerce (sql-array-elements acl) 'list))
        (usage (sql-acl-rights-mask "U")))
    (dolist (grantee grantees)
      (when (and (not revoke-p) grant-option-p)
        (check-language-grant-option-cycle items grantee grantor (sql-role-memberships)))
      (let* ((position (position-if (lambda (item)
                                      (and (eql grantee (sql-aclitem-grantee item))
                                           (eql grantor (sql-aclitem-grantor item))))
                                    items))
             (item (when position (nth position items))))
        (cond
          ((and revoke-p (not grant-option-p))
           (when item (setf items (remove item items :test #'eq :count 1))))
          ((and revoke-p (not item)) nil)
          (t
           (let ((updated (make-sql-aclitem
                           :grantee grantee :grantor grantor
                           :privileges usage
                           :grant-options (cond (revoke-p 0)
                                                (grant-option-p usage)
                                                (item (sql-aclitem-grant-options item))
                                                (t 0)))))
             (if position
                 (setf (nth position items) updated)
                 (setf items (nconc items (list updated)))))))
        (when (and revoke-p item (logtest usage (sql-aclitem-grant-options item)))
          (setf items (revoke-dependent-language-grants items grantee cascade-p
                                                        (sql-role-memberships))))))
    (make-catalog-array :aclitem items)))

(defun select-language-grantor (items role superuser-p memberships)
  "Prefer the current role, then the nearest inherited role with a direct grant option.
Membership predicates answer reachability only, so grantor attribution needs
a breadth-first walk. Visit sibling roles in C's member-role index order."
  (when (or superuser-p (eql role +bootstrap-role-oid+))
    (return-from select-language-grantor +bootstrap-role-oid+))
  (let ((queue (make-array 8 :adjustable t :fill-pointer 0))
        (seen (make-hash-table :test #'eql))
        (memberships (sort (copy-list memberships) #'< :key #'second)))
    (setf (gethash role seen) t)
    (vector-push-extend role queue)
    (loop for index from 0
          while (< index (length queue))
          do (let ((candidate (aref queue index)))
               (when (language-acl-grant-option-p items candidate)
                 (return-from select-language-grantor candidate))
               (loop for (nil granted grantee nil nil inherit-p) in memberships
                     when (and inherit-p (eql grantee candidate) (not (gethash granted seen)))
                       do (setf (gethash granted seen) t)
                          (vector-push-extend granted queue)))))
  role)

(defun prepare-language-acl-edit (stream language ast grantees explicit-grantor role superuser-p memberships)
  "Return a staged ACL edit after checking the selected grantor's rights."
  (let* ((oid (second language))
         (name (third language))
         (revoke-p (getf ast :revoke-p))
         (prior (sql-language-acl oid))
         (acl (sql-language-acl-or-default oid prior))
         (items (sql-array-elements acl))
         (grantor (or explicit-grantor
                      (select-language-grantor items role superuser-p memberships)))
         (updated
           (cond ((language-acl-grant-option-p items grantor)
                  (merge-language-acl acl grantees revoke-p (getf ast :grant-option-p)
                                      :grantor grantor :cascade-p (getf ast :cascade-p)))
                 ((sql-language-privilege-p oid grantor t t)
                  (send-notice stream
                               (format nil "no privileges ~a for \"~a\""
                                       (if revoke-p "could be revoked" "were granted") name)
                               "WARNING" (if revoke-p "01006" "01007"))
                  acl)
                 (t
                  (ereport "42501" "permission denied for language ~a" name)))))
    (unless (and prior (equalp prior updated))
      (cons oid updated))))

(defun exec-stage-language-acl (stream ast)
  "Stage trusted-language ACL changes in the WAL-backed catalog transaction."
  (let* ((revoke-p (getf ast :revoke-p))
         (grant-option-p (getf ast :grant-option-p))
         (languages (mapcar (lambda (name)
                              (or (sql-language-entry name)
                                  (ereport "42704" "language \"~a\" does not exist" name)))
                            (getf ast :languages)))
         (grantees (mapcar (lambda (identity)
                             (if (eq identity :public)
                                 0
                                 (sql-privilege-role-identity (sql-role-specifier-name identity))))
                           (getf ast :grantees))))
    (dolist (privilege (getf ast :privileges))
      (unless (string= privilege "usage")
        (ereport "0LP01" "invalid privilege type ~a for language" (string-upcase privilege))))
    (dolist (language languages)
      (unless (fifth language)
        (error 'pg-error :sqlstate "42809"
                         :message (format nil "language \"~a\" is not trusted" (third language))
                         :detail "GRANT and REVOKE are not allowed on untrusted languages, because only superusers can use untrusted languages.")))
    (when (and (not revoke-p) grant-option-p (member 0 grantees))
      (ereport "0LP01" "grant options can only be granted to roles"))
    (multiple-value-bind (role superuser-p) (sql-current-role-identity)
      (let* ((transaction (begin-catalog-ddl))
             (grantor-name (sql-role-specifier-name (getf ast :grantor)))
             (grantor (and grantor-name (sql-privilege-role-identity grantor-name))))
        (with-write-catalog-locks
          (let ((memberships (sql-role-memberships)))
            (when (and grantor (not superuser-p) (not (eql role grantor))
                       (not (sql-role-membership-p role grantor :usage memberships)))
              (ereport "42501" "must inherit privileges of role \"~a\"" grantor-name))
            (let ((edits (loop for language in languages
                               for edit = (prepare-language-acl-edit
                                           stream language ast grantees grantor role superuser-p memberships)
                               when edit collect edit)))
              (when edits
                (admit-local-catalog-change transaction "language ACL changes are unsupported during logical capture")
                (dolist (edit edits)
                  (catalog-transaction-stage transaction :language-acl (car edit) (cdr edit)))))))))
    (send-command-complete stream (if revoke-p "REVOKE" "GRANT"))))
