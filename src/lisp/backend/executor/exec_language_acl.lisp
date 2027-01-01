;;;; Choose a grantor and stage language privilege changes.

(in-package #:pg)

(defun language-acl-grant-option-p (items role &optional memberships)
  (acl-grant-option-p items role +bootstrap-role-oid+ (sql-acl-rights-mask "U") memberships))

(defun merge-language-acl (acl grantees revoke-p grant-option-p &key cascade-p (grantor +bootstrap-role-oid+))
  (merge-object-acl acl grantees +bootstrap-role-oid+ grantor (sql-acl-rights-mask "U")
                    revoke-p grant-option-p cascade-p))

(defun select-language-grantor (items role superuser-p memberships)
  "Prefer the current role, then the nearest inherited role with a direct option."
  (if superuser-p +bootstrap-role-oid+
      (or (find-if (lambda (candidate) (language-acl-grant-option-p items candidate))
                   (sql-inherited-role-oids role memberships))
          role)))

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
         (languages (mapcar (lambda (name)
                              (or (sql-language-entry name)
                                  (ereport "42704" "language \"~a\" does not exist" name)))
                            (getf ast :languages)))
         (grantees (resolve-acl-grantees ast)))
    (dolist (privilege (getf ast :privileges))
      (unless (string= privilege "usage")
        (ereport "0LP01" "invalid privilege type ~a for language" (string-upcase privilege))))
    (dolist (language languages)
      (unless (fifth language)
        (error 'pg-error :sqlstate "42809"
                         :message (format nil "language \"~a\" is not trusted" (third language))
                         :detail "GRANT and REVOKE are not allowed on untrusted languages, because only superusers can use untrusted languages.")))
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
