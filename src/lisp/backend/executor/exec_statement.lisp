;;;; exec_statement.lisp -- Statement dispatch and simple query execution.

(in-package #:pg)

(defun execute-in-transaction-body (stream ast)
  "Execute AST and collect DDL replies through transaction completion.
Replicated DDL gets a short subscriber preflight even if execution returns
without a change; each actual publication captures its own schema precondition."
  (let ((implicit (not (or (backend-explicit *backend*)
                           (backend-implicit-query-block *backend*))))
        (stage-ddl-p (staged-catalog-ddl-p ast))
        (logical-ddl-responses nil)
        (copy-row-count nil)
        (*defining-persistent-expression-p*
          (member (getf ast :type) '(:create-table :alter-table :create-view :create-index)))
        (*concurrent-index-snapshot-safe-p*
          (or (member (getf ast :type) '(:create-index :drop-index :alter-index
                                         :drop-table :alter-table))
              (and (eq :truncate (getf ast :type))
                   (eq :read-committed (backend-isolation-level *backend*))))))
    (when (and (backend-transaction-read-only-p)
               (member (getf ast :type)
                       '(:insert :update :delete :copy-from :truncate :create-table :drop-table
                         :create-view :drop-view :create-index :drop-index :alter-index :alter-table
                         :create-function :drop-function
                         :apply-sequence-state :analyze)))
      (ereport "25006" "cannot execute write statement in a read-only transaction"))
    (when (find :add-foreign-key (getf ast :actions) :key (lambda (action) (getf action :action)))
      (ereport "0A000" "foreign key enforcement is not available"))
    (when (and (catalog-change-p ast) (backend-role-changes *backend*))
      (ereport "0A000" "role changes cannot share a transaction with other catalog changes"))
    (when (and (catalog-change-p ast) (not stage-ddl-p)
               (or (backend-explicit *backend*)
                   (catalog-transaction-has-changes-p (backend-catalog-transaction *backend*))))
      (ereport "0A000"
               "this catalog change is not supported inside the current transaction block"))
    (when (member (getf ast :type) '(:create-table :create-sequence))
      (ensure-sql-creation-schema))
    (with-statement-snapshot (snap #'statement-start)
      (handler-case
          (flet ((execute-body ()
                   (case (getf ast :type)
                     (:select (exec-select stream ast))
                     (:do (exec-do stream ast))
                     (:set-constraints (exec-set-constraints stream ast))
                     ((:create-role :alter-role :grant-role-function) (exec-role-change stream ast))
                     (:copy-to (setf copy-row-count (exec-copy-to stream ast)))
                     (:copy-from
                      (note-backend-command-id-used)
                      (setf copy-row-count (exec-copy-from stream ast)))
                     (:explain (exec-explain stream ast))
                     (:analyze (exec-analyze stream ast))
                     (:insert (note-backend-command-id-used)
                      (let ((*wal-row-page-write-p* t)) (exec-insert stream ast)))
                     (:update (note-backend-command-id-used)
                      (let ((*wal-row-page-write-p* t)) (exec-update stream ast)))
                     (:delete (note-backend-command-id-used)
                      (let ((*wal-row-page-write-p* t)) (exec-delete stream ast)))
                     (:truncate (exec-truncate stream ast))
                     (:create-table (if stage-ddl-p
                                        (exec-stage-create-table stream ast)
                                        (exec-create-table stream ast)))
                     (:drop-table (if stage-ddl-p
                                      (exec-stage-drop-table stream ast)
                                      (exec-drop-table stream ast)))
                     (:create-view (exec-stage-create-view stream ast))
                     (:drop-view (exec-stage-drop-view stream ast))
                     (:create-function (exec-stage-create-function stream ast))
                     (:drop-function (exec-stage-drop-function stream ast))
                     (:create-sequence (exec-create-sequence stream ast))
                     (:alter-sequence (exec-alter-sequence stream ast))
                     (:apply-sequence-state
                      (exec-apply-sequence-state stream ast))
                     (:drop-sequence (exec-drop-sequence stream ast))
                     (:create-publication (exec-create-publication stream ast))
                     (:alter-publication (exec-alter-publication stream ast))
                     (:drop-publication (exec-drop-publication stream ast))
                     (:create-index (if stage-ddl-p
                                        (exec-stage-create-index stream ast)
                                        (exec-create-index stream ast)))
                     (:drop-index (if stage-ddl-p
                                      (exec-stage-drop-index stream ast)
                                      (exec-drop-index stream ast)))
                     (:alter-index (exec-alter-index stream ast))
                     (:alter-table
                      (cond ((foreign-key-add-ddl-p ast) (exec-stage-add-foreign-key stream ast))
                            ((and stage-ddl-p (eq :validate-constraint (getf ast :action)))
                             (exec-stage-validate-foreign-key stream ast))
                            ((column-evolution-ddl-p ast) (exec-stage-column-evolution stream ast))
                            (t (exec-alter-table stream ast))))
                     (t (ereport "0A000" "unsupported statement")))))
            (if (and (ddl-p ast) (not stage-ddl-p))
                (with-schema-write-lock
                  (multiple-value-bind (result responses)
                      (call-with-logical-ddl-response-collection
                       (lambda ()
                         (when *logical-event-schema-contract*
                           (with-logical-ddl-publication (ast) (values)))
                         (execute-body)))
                    (setf logical-ddl-responses responses)
                    result))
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

(defun execute-in-transaction (stream ast)
  "Run a statement in the current transaction or in an ordinary autocommit scope."
  (when (concurrent-index-ddl-p ast)
    (ereport "25001" "concurrent index commands must run as top-level statements"))
  (if (and (ddl-p ast) (not (staged-catalog-ddl-p ast)))
      (call-with-prepared-final-ddl (lambda () (execute-in-transaction-body stream ast)))
      (execute-in-transaction-body stream ast)))

(defun rollback-backend-savepoint (backend checkpoint)
  "Restore the heap, logical stream, locks and portals to CHECKPOINT."
  (handler-case
      (progn
        (when (fboundp 'restore-savepoint-portals)
          (funcall 'restore-savepoint-portals (backend-savepoint-portal-checkpoint checkpoint)))
        (undo-heap-to-savepoint (backend-savepoint-heap-checkpoint checkpoint))
        (restore-backend-savepoint-logical-state backend checkpoint)
        (restore-on-conflict-row-locks
         (backend-xid backend) (backend-savepoint-conflict-row-checkpoint checkpoint))
        (restore-foreign-key-savepoint-state backend (backend-savepoint-foreign-key-state checkpoint))
        (restore-savepoint-relation-access backend (backend-savepoint-relation-access-checkpoint checkpoint))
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

(defun execute-statement (stream ast)
  (let ((type (getf ast :type)))
    (when (and (eq (backend-state *backend*) :aborted)
               (not (member type '(:commit :rollback :rollback-to-savepoint))))
      (ereport "25P02"
               "current transaction is aborted, commands ignored until end of transaction block"))
    ;; Every command still passes the cluster recovery guard before dispatch.
    ;; A failed transaction exits above without executing any command.
    (recovery-check-statement ast)
    (when (and (backend-savepoints *backend*)
               (not (member type '(:select :explain :insert :update :delete :copy-to :copy-from
                                   :savepoint :release-savepoint :rollback-to-savepoint
                                   :set-constraints :show :begin :commit :rollback))))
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
      (:apply-logical-event (exec-apply-logical-event stream ast))
      (otherwise (execute-in-transaction stream ast)))))

(defun implicit-query-block-statements-p (statements)
  "Recognize the supported multi-statement subset for an idle implicit query block.
Transaction options and session characteristics are excluded."
  (and (rest statements)
       (every (lambda (statement)
                (and (or (stageable-catalog-ddl-p statement)
                         (member (getf statement :type) '(:select :insert :update :delete :copy-from :truncate :set :set-constraints :reset :show :do
                                                          :create-role :alter-role :grant-role-function)))
                     (not (getf statement :transaction-options-p))
                     (not (getf statement :session-characteristics-p))))
              statements)))

(defvar *extended-simple-multi-p* nil)

(defun begin-extended-implicit-query-block ()
  (sb-sys:without-interrupts
    (clear-backend-command-id-used *backend*)
    (setf (backend-read-only *backend*) (backend-transaction-read-only-p *backend*)
          (backend-settings-transaction-start *backend*) (copy-session-settings (backend-settings *backend*))
          (backend-implicit-query-block *backend*) t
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
           (when (and *extended-simple-multi-p*
                      (eq (backend-state *backend*) :idle)
                      (not (member (getf ast :type) '(:begin :commit :rollback))))
             (begin-extended-implicit-query-block))
           (arm-statement-timeout)
           (let ((*defer-command-complete-p* (and implicit-block-p (null (rest tail)))))
             (unwind-protect
                  (progn
                    (check-for-interrupts)
                    (let ((*statement-command-start-advance-p* nil))
                      (execute-simple-query-statement stream ast))
                    (when (and (eq (backend-state *backend*) :in-progress)
                               (not (member (getf ast :type) '(:begin :commit :rollback))))
                      (incf (backend-command-id *backend*))))
               (clear-statement-timeout)))))

(defun execute-simple-query-statements (stream statements)
  "Execute an eligible idle simple-query message as one implicit transaction.
Protect setup, commit completion and abort cleanup from interrupts; statement
execution and final network output remain interruptible. The last command tag
is sent only after commit."
  (check-rewind-sql-statements statements)
  (when (rest statements)
    (let ((concurrent (find-if #'concurrent-index-ddl-p statements)))
      (when concurrent (check-concurrent-index-transaction concurrent t))))
  (when *extended-simple-multi-p*
    (return-from execute-simple-query-statements
      (execute-query-statements stream statements t)))
  (if (and (eq (backend-state *backend*) :idle)
           (implicit-query-block-statements-p statements))
      (let ((*deferred-command-completes* nil)
            (complete-p nil))
        (sb-sys:without-interrupts
          (unwind-protect
               (progn
                 (clear-backend-command-id-used *backend*)
                 (setf (backend-settings-transaction-start *backend*)
                       (copy-session-settings (backend-settings *backend*))
                       (backend-implicit-query-block *backend*) t
                       (backend-command-id *backend*) 0)
                 (set-backend-state *backend* :in-progress)
                 (sb-sys:with-local-interrupts
                   (execute-query-statements stream statements t))
                 (commit-transaction)
                 (setf complete-p t)
                 (sb-sys:with-local-interrupts
                   (dolist (response (nreverse *deferred-command-completes*))
                     (apply #'send-command-complete response))))
            (unless complete-p
              (unwind-protect (abort-transaction)
                (restore-session-settings stream))))))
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
                       (let ((stmts (if statements-p statements
                                        (parse-statements
                                         query :collect-activity-text-p t
                                               :collect-statement-text-p (when *statement-statistics-store* :defer)))))
                         (check-for-interrupts)
                         (prog1
                             (cond
                               (prepare-only-p stmts)
                               ((null stmts) (send-empty-query-response stream))
                               (t
                                (execute-simple-query-statements stream stmts)))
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
