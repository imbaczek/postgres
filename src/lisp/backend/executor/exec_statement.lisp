;;;; exec_statement.lisp -- Statement dispatch and simple query execution.

(in-package #:pg)

(defun check-statement-transaction-admission (ast stage-ddl-p)
  "Check transaction restrictions before acquiring the statement snapshot."
  (when (and (backend-transaction-read-only-p)
             (member (getf ast :type)
                     '(:insert :update :delete :merge :copy-from :truncate :create-table :drop-table
                       :create-view :drop-view :create-index :drop-index :alter-index :alter-table
                       :create-function :alter-function :drop-function :comment-function :language-acl
                       :create-sequence :alter-sequence :drop-sequence
                       :apply-sequence-state :analyze)))
    (cond ((and (eq (getf ast :type) :drop-function) (getf ast :routine-p))
           (ereport "25006" "cannot execute DROP ROUTINE in a read-only transaction"))
          ((eq (getf ast :type) :language-acl)
           (ereport "25006" "cannot execute ~a in a read-only transaction"
                    (if (getf ast :revoke-p) "REVOKE" "GRANT")))
          (t (ereport "25006" "cannot execute write statement in a read-only transaction"))))
  (when (find :add-foreign-key (getf ast :actions) :key (lambda (action) (getf action :action)))
    (ereport "0A000" "foreign key enforcement is not available"))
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
                                         :drop-table :alter-table))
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
                            ((foreign-key-add-ddl-p ast) (exec-stage-add-foreign-key stream ast))
                            ((and stage-mode (eq :validate-constraint (getf ast :action)))
                             (exec-stage-validate-foreign-key stream ast))
                            (stage-mode (exec-stage-table-alteration stream ast))
                            (t (exec-alter-table stream ast))))
                     (t (ereport "0A000" "unsupported statement")))))
            (if (and (ddl-p ast) (not stage-mode))
                (setf logical-ddl-responses (execute-final-ddl stream ast #'execute-body))
                (execute-body)))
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

(defun call-with-prepared-final-ddl (function)
  "Protect cleanup after durable final DDL publication on every exit."
  (prepare-backend-final-ddl *backend*)
  (let ((context (backend-wal-obligation *backend*))
        (complete nil))
    (sb-sys:without-interrupts
      (unwind-protect
           (multiple-value-prog1
               (sb-sys:allow-with-interrupts
                 (sb-sys:with-local-interrupts (funcall function)))
             (setf complete t))
        (when (and (not complete) (transaction-wal-obligation-final-ddl-p context))
          (finish-failed-final-ddl *backend*))))))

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
  (let ((stage-mode (catalog-ddl-mode ast)))
    (flet ((execute ()
             (execute-in-transaction-body stream ast stage-mode require-staged-ddl-p)))
      (if (and (not require-staged-ddl-p) (ddl-p ast) (not stage-mode))
          (call-with-prepared-final-ddl #'execute)
          (execute)))))

(defun rollback-backend-savepoint (backend checkpoint)
  "Restore the heap, catalog, logical stream, locks and portals to CHECKPOINT."
  (handler-case
      (progn
        (abort-savepoint-attempts backend checkpoint)
        (when (fboundp 'restore-savepoint-portals)
          (funcall 'restore-savepoint-portals (backend-savepoint-portal-checkpoint checkpoint)))
        (undo-heap-to-savepoint (backend-savepoint-heap-checkpoint checkpoint))
        (restore-catalog-savepoint backend (backend-savepoint-catalog-checkpoint checkpoint))
        (setf (backend-role-changes backend)
              (copy-tree (backend-savepoint-role-changes checkpoint)))
        (restore-maintenance-savepoint backend (backend-savepoint-maintenance-checkpoint checkpoint))
        (restore-backend-savepoint-logical-state backend checkpoint)
        (restore-on-conflict-row-locks
         (backend-xid backend) (backend-savepoint-conflict-row-checkpoint checkpoint))
        (restore-foreign-key-savepoint-state backend (backend-savepoint-foreign-key-state checkpoint))
        (restore-savepoint-relation-access backend (backend-savepoint-relation-access-checkpoint checkpoint))
        (session-restore-savepoint-settings backend (backend-savepoint-session-setting-bindings checkpoint))
        (set-backend-state backend :in-progress))
    (error (condition)
      (unless (fatal-error-p condition) (abort-transaction))
      (error condition))))

(defun exec-savepoint-command (stream ast)
  "Manage named savepoints for heap writes and deferred foreign-key state."
  (let* ((backend *backend*)
         (name (getf ast :name))
         (type (getf ast :type))
         (stack (backend-savepoints backend)))
    (unless (backend-explicit backend)
      (ereport "25P01" "savepoint commands require an explicit transaction block"))
    (if (eq type :savepoint)
        (push (capture-backend-savepoint backend name) (backend-savepoints backend))
        (let* ((tail (member name stack :key #'backend-savepoint-name :test #'string=))
               (checkpoint (first tail)))
          (unless checkpoint (ereport "3B001" "savepoint ~s does not exist" name))
          (ecase type
            (:release-savepoint
             (setf (backend-savepoints backend) (rest tail))
             (unless (backend-savepoints backend)
               (setf (backend-heap-undo-log backend) nil)))
            (:rollback-to-savepoint
             (rollback-backend-savepoint backend checkpoint)
             (setf (backend-savepoints backend) tail))))))
  (send-command-complete stream (ecase (getf ast :type)
                                  (:savepoint "SAVEPOINT")
                                  (:release-savepoint "RELEASE")
                                  (:rollback-to-savepoint "ROLLBACK"))))

(defun execute-statement (stream ast &key require-staged-ddl-p)
  (let ((type (getf ast :type)))
    (when (and (eq (backend-state *backend*) :aborted)
               (not (member type '(:commit :rollback :rollback-to-savepoint))))
      (ereport "25P02"
               "current transaction is aborted, commands ignored until end of transaction block"))
    ;; Every command still passes the cluster recovery guard before dispatch.
    ;; A failed transaction exits above without executing any command.
    (recovery-check-statement ast)
    (when (and (backend-savepoints *backend*)
               (not (foreign-key-rename-ddl-p ast))
               (not (partition-catalog-ddl-p ast))
               (not (and (member type '(:set :reset))
                         (member (getf ast :name) *session-local-setting-names* :test #'string-equal)))
               (not (member type '(:select :explain :insert :update :delete :merge :copy-to :copy-from
                                   :savepoint :release-savepoint :rollback-to-savepoint
                                   :declare-cursor :fetch-cursor :move-cursor :close-cursor
                                   :set-constraints :show :deallocate :begin :commit :rollback
                                   :create-function :alter-function :comment-function :drop-function :call :do
                                   :grant-role-membership :revoke-role-membership :language-acl))))
      (abort-transaction-block)
      (ereport "0A000" "statement is unsupported inside an active savepoint"))
    (when (concurrent-index-ddl-p ast)
      (return-from execute-statement (execute-concurrent-index stream ast)))
    (case type
      (:begin (command-begin stream ast))
      (:commit (command-commit stream))
      (:rollback (command-rollback stream))
      ((:savepoint :release-savepoint :rollback-to-savepoint) (exec-savepoint-command stream ast))
      (:checkpoint (command-checkpoint stream))
      (:vacuum (exec-vacuum stream ast))
      (:set (exec-set stream ast))
      (:set-transaction-snapshot (exec-set-transaction-snapshot stream ast))
      (:reset (exec-reset stream ast))
      (:show (exec-show stream ast))
      (:deallocate (exec-deallocate stream ast))
      (:apply-logical-event (exec-apply-logical-event stream ast))
      (otherwise (execute-in-transaction stream ast require-staged-ddl-p)))))

(defun implicit-query-block-statements-p (statements)
  "Recognize the supported multi-statement subset for an implicit query block."
  (and (rest statements)
       (every (lambda (statement)
                (or (stageable-catalog-ddl-p statement)
                    (role-change-statement-p statement)
                    (member (getf statement :type)
                            '(:select :insert :update :delete :merge :copy-from :copy-to
                              :truncate :explain :set :set-constraints :reset :show :do :call
                              :begin :commit :rollback :savepoint :release-savepoint
                              :rollback-to-savepoint :set-transaction-snapshot :vacuum :checkpoint
                              :declare-cursor :fetch-cursor :move-cursor :close-cursor :deallocate))))
              statements)))

(defvar *extended-simple-multi-p* nil)

(defun begin-query-transaction (&key (implicit-query-block-p t)
                                  (isolation-level :read-committed)
                                  (read-only (backend-transaction-read-only-p *backend*)))
  "Start a transaction owned by the current query or procedural segment."
  (with-catalog-read-lock (synchronize-relation-name-cache-generation))
  (sb-sys:without-interrupts
    (clear-backend-command-id-used *backend*)
    (setf (backend-isolation-level *backend*) isolation-level
          (backend-read-only *backend*) read-only
          (backend-settings-transaction-start *backend*) nil
          (backend-implicit-query-block *backend*) implicit-query-block-p
          (backend-command-id *backend*) 0)
    (set-backend-state *backend* :in-progress)))

(defun execute-simple-query-statement (stream ast)
  "Withhold a standalone autocommit tag until execution and commit succeed."
  (if (or *defer-command-complete-p*
          (backend-explicit *backend*)
          (backend-implicit-query-block *backend*))
      (execute-statement stream ast)
      (let ((*deferred-command-completes* nil))
        (let ((*defer-command-complete-p* t))
          (execute-statement stream ast))
        ;; EXECUTE-STATEMENT commits autocommit work before returning. An
        ;; execution or commit error unwinds the private queue without output.
        (dolist (response (nreverse *deferred-command-completes*))
          (apply #'send-command-complete response)))))

(defun execute-query-statements (stream statements implicit-block-p)
  "Execute statements in order, deferring the last command tag in an implicit block.
Advance the command ID after each successful non-transaction statement."
  (loop for tail on statements
        for ast = (first tail)
        do (publish-backend-activity-query *backend* (getf ast :activity-statement-text))
           (when (and implicit-block-p
                      (eq (backend-state *backend*) :idle)
                      (not (member (getf ast :type) '(:begin :commit :rollback))))
             (begin-query-transaction))
           (arm-statement-timeout)
           (let ((*defer-command-complete-p* (and implicit-block-p (null (rest tail))))
                 (*simple-query-multiple-statements-p* (not (null (rest statements)))))
             (unwind-protect
                  (progn
                    (check-for-interrupts)
                    (let ((*statement-command-start-advance-p* nil)
                          (*simple-query-statement* ast))
                      (execute-simple-query-statement stream ast))
                    (when (and (eq (backend-state *backend*) :in-progress)
                               (not (member (getf ast :type) '(:begin :commit :rollback))))
                      (incf (backend-command-id *backend*))))
               (clear-statement-timeout)))))

(defun execute-simple-query-statements (stream statements)
  "Execute a supported multi-statement message with implicit transaction boundaries."
  (check-rewind-sql-statements statements)
  (when (rest statements)
    (let ((concurrent (find-if #'concurrent-index-ddl-p statements)))
      (when concurrent (check-concurrent-index-transaction concurrent t))))
  (when *extended-simple-multi-p*
    (return-from execute-simple-query-statements
      (execute-query-statements stream statements t)))
  (if (implicit-query-block-statements-p statements)
      (let ((*deferred-command-completes* nil)
            (complete-p nil))
        (sb-sys:without-interrupts
          (unwind-protect
               (progn
                 (sb-sys:with-local-interrupts
                   (execute-query-statements stream statements t))
                 (when (backend-implicit-query-block *backend*)
                   (commit-transaction))
                 (setf complete-p t)
                 (sb-sys:with-local-interrupts
                   (dolist (response (nreverse *deferred-command-completes*))
                     (apply #'send-command-complete response))))
            (unless complete-p
              ;; A statement can abort the implicit block before unwinding
              ;; here. It clears the block flag but leaves settings for undo.
              (cond ((backend-implicit-query-block *backend*)
                     (unwind-protect (abort-transaction)
                       (restore-session-settings stream)))
                    ((eq (backend-state *backend*) :idle)
                     (restore-session-settings stream)))))))
      (execute-query-statements stream statements nil)))

(defun exec-simple-query (stream query &key (start-execution-p t) (finish-execution-p t)
                                         (statements nil statements-p) prepare-only-p)
  (with-backend-query-execution (:start start-execution-p :finish finish-execution-p)
    (let ((completed-p nil) (result nil))
      (unwind-protect
           (setf result
                 (handler-case
                     (progn
                       (unless statements-p (publish-backend-activity-query *backend* query))
                       (arm-statement-timeout)
                       (multiple-value-bind (stmts *disposable-insert-rows*)
                           (cond (statements-p statements)
                                 ((or *statement-statistics-store* prepare-only-p)
                                  (parse-statements query :collect-activity-text-p t
                                                          :collect-statement-text-p (when *statement-statistics-store* :defer)))
                                 (t (parse-simple-message query)))
                         (check-for-interrupts)
                         (prog1
                             (cond
                               (prepare-only-p stmts)
                               ((null stmts) (send-empty-query-response stream))
                               (t (execute-simple-query-statements stream stmts)))
                           (setf completed-p t))))
                   (pg-error (e)
                     (clear-statement-timeout)
                     (if (fatal-error-p e) (error e)
                         (progn (note-query-error) (send-error-response stream e))))
                   (error (e)
                     (when (fatal-error-p e) (error e))
                     (clear-statement-timeout)
                     (note-query-error)
                     (send-error-response
                      stream (make-condition 'pg-error :sqlstate "XX000"
                                                       :message (princ-to-string e))))))
        ;; A drain-lane parse-only pass shares the first statement's deadline
        ;; with its immediate execution pass. The frontend lifecycle clears it too.
        (unless (and prepare-only-p completed-p) (clear-statement-timeout)))
      (values result completed-p))))
