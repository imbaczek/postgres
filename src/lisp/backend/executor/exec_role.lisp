;;;; Stage role and membership changes in the cluster-wide role transaction.

(in-package #:pg)

(defun role-change-statement-p (ast)
  "Recognize utilities staged by the cluster-wide role transaction."
  (member (getf ast :type)
          '(:create-role :alter-role :grant-role-function :grant-role-membership :revoke-role-membership)))

(defun exec-role-change (stream ast)
  (when (backend-transaction-read-only-p)
    (ereport "25006" "cannot change roles in a read-only transaction"))
  (unless (string= (backend-startup-user *backend*) "postgres")
    (ereport "42501" "permission denied to change roles"))
  (when (or (backend-xid *backend*) (backend-final-ddl-committed-p *backend*)
            (catalog-transaction-has-changes-p (backend-catalog-transaction *backend*)))
    (ereport "0A000" "role changes cannot share a transaction with data or other catalog changes"))
  (if (member (getf ast :type) '(:grant-role-membership :revoke-role-membership))
      (let ((revoke-p (eq (getf ast :type) :revoke-role-membership)))
        (dolist (unchanged (stage-role-membership-change *backend* ast))
          (destructuring-bind (member role) unchanged
            (send-notice stream
                         (format nil "role \"~a\" has ~a been granted membership in role \"~a\" by role \"postgres\""
                                 member (if revoke-p "not" "already") role)
                         (if revoke-p "WARNING" "NOTICE") (if revoke-p "01000" "00000")))))
      (stage-catalog-role-change *backend* ast))
  (send-command-complete stream (ecase (getf ast :type)
                                  (:create-role "CREATE ROLE")
                                  (:alter-role "ALTER ROLE")
                                  (:grant-role-function "GRANT")
                                  (:grant-role-membership "GRANT ROLE")
                                  (:revoke-role-membership "REVOKE ROLE"))))
