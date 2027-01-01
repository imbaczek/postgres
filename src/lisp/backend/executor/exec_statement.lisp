;;;; Savepoints, top-level dispatch and simple query execution.

(in-package #:pg)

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
    ;; Message preflight prevents a permitted prefix from running. Recheck each
    ;; execution too, because a grant can be revoked after Parse or Bind.
    (when (backend-maintenance-only-p *backend*)
      (check-restricted-sql-statements (list ast)))
    (when (and (backend-savepoints *backend*)
               (not (database-ddl-p ast))
               (not (staged-constraint-change-p ast :savepoint-p t))
               (not (and (eq type :alter-table) (eq (getf ast :action) :owner)))
               (not (partition-catalog-ddl-p ast))
               (not (and (member type '(:set :reset))
                         (member (getf ast :name) *session-local-setting-names* :test #'string-equal)))
               (not (member type '(:select :explain :insert :update :delete :merge :copy-to :copy-from
                                   :savepoint :release-savepoint :rollback-to-savepoint
                                   :declare-cursor :fetch-cursor :move-cursor :close-cursor
                                   :set-constraints :show :deallocate :begin :commit :rollback
                                   :create-function :alter-function :comment-function :drop-function :call :do
                                   :grant-role-membership :revoke-role-membership :language-acl :table-acl))))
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
                              :create-database :drop-database
                              :begin :commit :rollback :savepoint :release-savepoint
                              :rollback-to-savepoint :set-transaction-snapshot :vacuum :checkpoint
                              :declare-cursor :fetch-cursor :move-cursor :close-cursor :deallocate))))
              statements)))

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

(defun execute-simple-query-statements (stream statements &optional pipelined-p)
  "A Query following Execute inherits its implicit block until the last command.
Only start a fresh block for a supported batch or after a transaction command."
  (check-restricted-sql-statements statements)
  (when (rest statements)
    (let ((concurrent (find-if #'concurrent-index-ddl-p statements)))
      (when concurrent (check-concurrent-index-transaction concurrent t)))
    ;; Never autocommit a prefix if this batch cannot use an implicit block.
    (let ((database (find-if #'database-ddl-p statements)))
      (when (and database (not (or pipelined-p (implicit-query-block-statements-p statements))))
        (check-database-ddl-admission database t))))
  (if (or pipelined-p (implicit-query-block-statements-p statements))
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
                                         (statements nil statements-p) prepare-only-p pipelined-p)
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
                             (if prepare-only-p
                                 stmts
                                 (progn
                                   (when (or stmts pipelined-p)
                                     (execute-simple-query-statements stream stmts pipelined-p))
                                   ;; EmptyQueryResponse also follows a successful commit.
                                   (unless stmts (send-empty-query-response stream))))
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
