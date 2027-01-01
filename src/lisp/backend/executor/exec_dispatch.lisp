;;;; Dispatch row changes, utility statements and DDL inside a transaction.

(in-package #:pg)

(defun commit-ddl-and-flush-responses (responses)
  "Commit a DDL command before sending its deferred success and notice replies."
  (commit-transaction)
  (flush-logical-ddl-deferred-responses responses))

(defun check-statement-transaction-admission (ast stage-ddl-p)
  "Check transaction restrictions before acquiring the statement snapshot."
  (when (and (backend-transaction-read-only-p)
             (member (getf ast :type)
                     '(:insert :update :delete :merge :copy-from :truncate :create-table :drop-table
                       :create-view :drop-view :create-index :drop-index :alter-index :alter-table
                       :create-function :alter-function :drop-function :comment-function :language-acl :table-acl
                       :create-sequence :alter-sequence :drop-sequence
                       :apply-sequence-state :analyze)))
    (cond ((and (eq (getf ast :type) :drop-function) (getf ast :routine-p))
           (ereport "25006" "cannot execute DROP ROUTINE in a read-only transaction"))
          ((member (getf ast :type) '(:language-acl :table-acl))
           (ereport "25006" "cannot execute ~a in a read-only transaction"
                    (if (getf ast :revoke-p) "REVOKE" "GRANT")))
          (t (ereport "25006" "cannot execute write statement in a read-only transaction"))))
  (when (and (catalog-change-p ast) (backend-role-changes *backend*))
    (ereport "0A000" "role changes cannot share a transaction with other catalog changes"))
  (when (and (catalog-change-p ast) (not stage-ddl-p)
             (or (backend-explicit *backend*)
                 (catalog-transaction-has-changes-p (backend-catalog-transaction *backend*))))
    (ereport "0A000"
             "this catalog change is not supported inside the current transaction block"))
  (when (and (member (getf ast :type) '(:create-table :create-sequence))
             (not (equal (getf ast :schema) "public")))
    (ensure-sql-creation-schema)))

(defvar *simple-query-multiple-statements-p* nil)

(defun execute-row-change (stream ast)
  "Start a modifying command before any executor can write heap or WAL pages."
  (note-backend-command-id-used)
  (let ((*wal-row-page-write-p* t))
    (ecase (getf ast :type)
      (:insert (exec-insert stream ast))
      (:update (exec-update stream ast))
      (:delete (exec-delete stream ast))
      (:merge (exec-merge stream ast)))))

(defun execute-final-ddl (stream ast function)
  "Collect ordinary DDL responses until commit. If a target joined a
partition hierarchy before admission, unwind the schema and relation
gates first. Stage that one change using the original object identities."
  (restart-case
      (with-schema-write-lock
        (nth-value 1
                   (call-with-logical-ddl-response-collection
                    (lambda ()
                      (when *logical-event-schema-contract*
                        (with-logical-ddl-publication (ast) (values)))
                      (funcall function)))))
    (stage-partition-ddl (target &optional index)
      (ecase (getf ast :type)
        (:drop-table (exec-stage-drop-table stream ast target))
        (:alter-table (exec-partition-alter stream ast target index))
        (:alter-index (exec-partition-index-rename stream ast target)))
      nil)))

(defun execute-pending-constraint-drop (stream ast standalone-p)
  "Keep the transaction's relation gate across a switch to final DDL.
Only standalone statements can publish a CHECK or unique index this way."
  (restart-case (progn (exec-stage-table-alteration stream ast) nil)
    (publish-constraint-drop ()
      (check-statement-transaction-admission ast nil)
      (unless standalone-p (ereport "0A000" "this constraint drop cannot be staged"))
      (execute-final-ddl stream ast (lambda () (exec-alter-table stream ast))))))

(defun execute-in-transaction-body (stream ast stage-mode require-staged-ddl-p)
  "Execute AST and collect DDL replies through transaction completion.
Replicated DDL gets a short subscriber preflight even if execution returns
without a change; each actual publication captures its own schema precondition."
  (let ((implicit (not (or (backend-explicit *backend*)
                           (backend-implicit-query-block *backend*))))
        (*nonatomic-plpgsql-p*
          (and (member (getf ast :type) '(:call :do))
               (not (or (backend-explicit *backend*) *simple-query-multiple-statements-p*))
               (or *procedural-wire-portal* (not (backend-implicit-query-block *backend*)))))
        (*plpgsql-transaction-segment* 0)
        (logical-ddl-responses nil)
        (copy-row-count nil)
        (*persistent-expression-context*
          (when (member (getf ast :type) '(:create-table :alter-table :create-view :create-index))
            :untracked))
        (*concurrent-index-snapshot-safe-p*
          ;; ANALYZE only reads the heap. It may queue behind the index build
          ;; whose validation is waiting for older index-using snapshots.
          (or (member (getf ast :type) '(:analyze :create-index :drop-index :alter-index
                                         :drop-table :alter-table :table-acl))
              (and (eq :truncate (getf ast :type))
                   (eq :read-committed (backend-isolation-level *backend*))))))
    (check-statement-transaction-admission ast stage-mode)
    (when (eq (getf ast :type) :create-index) (check-index-storage-method ast))
    (when (and require-staged-ddl-p (not (or stage-mode (role-change-statement-p ast))))
      (ereport "0A000" "this catalog change cannot be staged in an extended query"))
    (with-statement-snapshot (snap #'statement-start)
      (handler-case
          (flet ((execute-body ()
                   (case (getf ast :type)
                     (:select (exec-select stream ast))
                     (:declare-cursor (exec-declare-cursor stream ast))
                     ((:fetch-cursor :move-cursor) (exec-fetch-cursor stream ast))
                     (:close-cursor (exec-close-cursor stream ast))
                     (:do (exec-do stream ast))
                     (:call (exec-call stream ast))
                     (:set-constraints (exec-set-constraints stream ast))
                     ((:create-role :alter-role :grant-role-function :grant-role-membership :revoke-role-membership) (exec-role-change stream ast))
                     (:copy-to (setf copy-row-count (exec-copy-to stream ast)))
                     (:copy-from
                      (note-backend-command-id-used)
                      (setf copy-row-count (exec-copy-from stream ast)))
                     (:explain (exec-explain stream ast))
                     (:analyze (exec-analyze stream ast))
                     ((:create-database :drop-database) (exec-database-ddl stream ast))
                     ((:insert :update :delete :merge) (execute-row-change stream ast))
                     (:truncate (exec-truncate stream ast))
                     (:create-table (if stage-mode
                                        (exec-stage-create-table stream ast)
                                        (exec-create-table stream ast)))
                     (:drop-table (if stage-mode
                                      (exec-stage-drop-table stream ast)
                                      (exec-drop-table stream ast)))
                     (:create-view (exec-stage-create-view stream ast))
                     (:drop-view (exec-stage-drop-view stream ast))
                     (:create-function (exec-stage-create-function stream ast))
                     (:alter-function (exec-stage-alter-function stream ast))
                     (:drop-function (exec-stage-drop-function stream ast))
                     (:comment-function (exec-stage-comment-function stream ast))
                     (:language-acl (exec-stage-language-acl stream ast))
                     (:table-acl (exec-stage-table-privileges stream ast))
                     (:create-sequence (exec-create-sequence stream ast))
                     (:alter-sequence (exec-alter-sequence stream ast))
                     (:apply-sequence-state
                      (exec-apply-sequence-state stream ast))
                     (:drop-sequence (if stage-mode
                                         (exec-stage-drop-sequence stream ast)
                                         (exec-drop-sequence stream ast)))
                     (:create-publication (exec-create-publication stream ast))
                     (:alter-publication (exec-alter-publication stream ast))
                     (:drop-publication (exec-drop-publication stream ast))
                     (:create-index (if stage-mode
                                        (exec-stage-create-index stream ast)
                                        (exec-create-index stream ast)))
                     (:drop-index (if stage-mode
                                      (exec-stage-drop-index stream ast)
                                      (exec-drop-index stream ast)))
                     (:alter-index (if stage-mode
                                       (exec-partition-index-rename stream ast)
                                       (exec-alter-index stream ast)))
                     (:alter-table
                      (cond ((eq stage-mode :partition) (exec-partition-alter stream ast))
                            ((eq (getf ast :action) :owner) (exec-stage-table-privileges stream ast))
                            ((and stage-mode (eq :validate-constraint (getf ast :action)))
                             (exec-stage-validate-foreign-key stream ast))
                            (stage-mode (exec-stage-table-alteration stream ast))
                            (t (exec-alter-table stream ast))))
                     (t (ereport "0A000" "unsupported statement")))))
            (cond ((and (eq stage-mode :staged) (single-constraint-drop-p ast))
                   (setf logical-ddl-responses
                         (execute-pending-constraint-drop stream ast (and implicit (not require-staged-ddl-p)))))
                  ((and (ddl-p ast) (not stage-mode))
                   (setf logical-ddl-responses (execute-final-ddl stream ast #'execute-body)))
                  (t (execute-body))))
        (error (e)
          (if (or (fatal-error-p e) (backend-final-ddl-committed-p *backend*))
              (error e)
              (progn
                (if implicit
                    (progn
                      (abort-transaction)
                      (restore-session-settings stream))
                    (abort-transaction-block))
                (error e))))))
    ;; postgres.c:exec_simple_query commits before EndCommand reports success.
    (when implicit
      (if logical-ddl-responses
          (commit-ddl-and-flush-responses logical-ddl-responses)
          (commit-transaction)))
    (when copy-row-count
      (send-copy-command-complete stream copy-row-count))))

(defun concurrent-index-ddl-p (ast)
  (and (getf ast :concurrently)
       (member (getf ast :type) '(:create-index :drop-index))))

(defun check-concurrent-index-transaction (ast &optional multi-statement-p)
  (when (or multi-statement-p
            (not (eq (backend-state *backend*) :idle)))
    (ereport "25001" "~a cannot run inside a transaction block"
             (if (eq :create-index (getf ast :type))
                 "CREATE INDEX CONCURRENTLY" "DROP INDEX CONCURRENTLY"))))

(defun execute-concurrent-index (stream ast)
  (check-concurrent-index-transaction ast)
  (when (backend-transaction-read-only-p)
    (ereport "25006" "cannot execute write statement in a read-only transaction"))
  (prepare-xid-wraparound-for-statement *backend*)
  (ecase (getf ast :type)
    (:drop-index (exec-drop-index-concurrently stream ast))
    (:create-index (exec-create-index-concurrently stream ast))))

(defun execute-in-transaction (stream ast &optional require-staged-ddl-p)
  "Run a statement in the current transaction or in an ordinary autocommit scope."
  (when (concurrent-index-ddl-p ast)
    (ereport "25001" "concurrent index commands must run as top-level statements"))
  (when (database-ddl-p ast)
    (check-database-ddl-admission ast *simple-query-multiple-statements-p*))
  (let ((stage-mode (catalog-ddl-mode ast)))
    (flet ((execute ()
             (execute-in-transaction-body stream ast stage-mode require-staged-ddl-p)))
      (if (and (not require-staged-ddl-p) (ddl-p ast)
               (or (not stage-mode) (and (eq stage-mode :staged) (single-constraint-drop-p ast))))
          (call-with-prepared-final-ddl #'execute)
          (execute)))))
