;;;; Dispatch parsed frontend operations and run bound portals through Sync.

(in-package #:pg)

(defun extended-execute-concurrent-index (stream state ast)
  "Finish a standalone utility immediately, preserving the surrounding Sync."
  (when (and (extended-query-state-implicit-p state)
             (not (extended-query-state-executed-in-cycle-p state))
             (not (backend-explicit *backend*)))
    ;; Parse and Bind can establish a planning horizon. With no prior Execute
    ;; this is not an implicit pipeline transaction for utility admission.
    (commit-transaction)
    (setf (extended-query-state-implicit-p state) nil))
  (let ((*deferred-command-completes* nil))
    (let ((*defer-command-complete-p* t))
      (execute-concurrent-index stream ast))
    (extended-clear-portals-for-backend *backend*)
    (dolist (response (nreverse *deferred-command-completes*))
      (apply #'send-command-complete response)))
  (clear-statement-timeout)
  t)

(defun extended-execute-vacuum (stream state ast)
  "Finish a standalone utility immediately, preserving the surrounding Sync."
  (when (and (extended-query-state-implicit-p state)
             (not (extended-query-state-executed-in-cycle-p state))
             (not (backend-explicit *backend*)))
    ;; Parse and Bind can establish a planning horizon. With no prior Execute
    ;; this is not an implicit pipeline transaction for utility admission.
    (commit-transaction)
    (setf (extended-query-state-implicit-p state) nil))
  (let ((*deferred-command-completes* nil))
    (let ((*defer-command-complete-p* t))
      (exec-vacuum stream ast))
    (extended-clear-portals-for-backend *backend*)
    (dolist (response (nreverse *deferred-command-completes*))
      (apply #'send-command-complete response)))
  (clear-statement-timeout)
  t)

(defun publish-extended-portal-activity (portal)
  (let* ((statement (extended-portal-statement portal))
         (queryid
           (cond
             ((extended-portal-select-p portal)
              (let ((execution (extended-select-execution-for portal)))
                (when execution (extended-select-execution-queryid execution))))
             ((member (getf (extended-statement-ast statement) :type) '(:insert :update :delete :merge))
              (let ((execution (extended-dml-execution-for portal)))
                (when execution (extended-dml-execution-queryid execution)))))))
    (publish-backend-activity-query *backend* (extended-statement-activity-text statement)
                                    :queryid queryid :immutable-p t)))

(defun execute-extended-show (stream portal limit)
  "Capture SHOW values on first Execute and drain the result across bounded pulls."
  (unless (extended-portal-executed-p portal)
    (let ((ast (extended-statement-ast (extended-portal-statement portal))))
      (setf (extended-portal-show-rows portal) (show-result-rows (getf ast :name)))))
  ;; Both wire formats encode text as its UTF-8 bytes.
  (loop for count from 1
        while (extended-portal-show-rows portal)
        do (send-data-row-text stream (pop (extended-portal-show-rows portal)))
        when (= count limit)
          do (return-from execute-extended-show (suspend-extended-portal stream)))
  (send-command-complete stream "SHOW")
  t)

(defun render-extended-explain (portal ast)
  "Render with the bound parameters and the first Execute's statement snapshot."
  (with-prepared-statement-bindings ((extended-portal-statement portal)
                                     :values (extended-portal-values portal)
                                     :publish-p t)
    (with-statement-snapshot
        (snapshot (lambda (registration) (statement-start registration nil)))
      (render-explain ast))))

(defun execute-extended-explain (stream portal limit)
  "Render once, then send bounded TEXT lines or a single JSON row."
  (when (extended-portal-explain-failed-p portal)
    (ereport "55000" "portal cannot be run"))
  (let* ((statement (extended-portal-statement portal))
         (ast (extended-statement-ast statement)))
    (unless (extended-portal-executed-p portal)
      (setf (extended-portal-explain-output portal) (render-extended-explain portal ast)))
    (let ((output (extended-portal-explain-output portal)))
      (when output
        (multiple-value-bind (next complete-p)
            (send-explain-output stream ast output (extended-portal-explain-offset portal) limit)
          (setf (extended-portal-explain-offset portal) next)
          (unless complete-p
            (return-from execute-extended-explain (suspend-extended-portal stream))))))
    (setf (extended-portal-explain-output portal) nil)
    (send-command-complete stream "EXPLAIN")
    t))

(defun execute-extended-call (stream portal name limit)
  "Execute CALL in the statement transaction and resume after its single output row."
  (when (or (extended-portal-call-failed-p portal)
            (and (extended-portal-executed-p portal)
                 (not (extended-portal-returns-rows-p portal))))
    (ereport "55000" "portal \"~a\" cannot be run" name))
  (when (extended-portal-executed-p portal)
    (send-command-complete stream "CALL")
    (return-from execute-extended-call t))
  (let* ((statement (extended-portal-statement portal))
         (*statement-command-start-advance-p* nil)
         (*call-result-format-codes* (extended-portal-result-formats portal))
         (*call-result-column-check* (lambda (columns) (extended-check-result-signature statement columns)))
         (*call-suspend-result-p* (and (extended-portal-returns-rows-p portal) (= limit 1))))
    (with-prepared-statement-bindings (statement
                                       :values (extended-portal-values portal)
                                       :publish-p t)
      (execute-statement stream (list* :bound-call (extended-portal-bound-call portal)
                                       (extended-statement-ast statement))))
    (not *call-suspend-result-p*)))

(defun extended-apply-execute (stream state operation)
  (destructuring-bind (kind name limit) operation
    (declare (ignore kind))
    (setf *extended-execute-keep-deadline-p* nil)
    (let ((portal (gethash name (extended-query-state-portals state))))
      (unless portal (ereport "34000" "portal \"~a\" does not exist" name))
      (unless (extended-statement-ast (extended-portal-statement portal))
        (write-message stream #\I #())
        (setf *extended-execute-keep-deadline-p* t)
        (return-from extended-apply-execute t))
      (publish-extended-portal-activity portal)
      (when (eq (backend-state *backend*) :aborted)
        (ereport "25P02" "current transaction is aborted, commands ignored until end of transaction block"))
      (when (rewind-restricted-sql-session-p)
        (check-rewind-sql-statements (list (extended-statement-ast (extended-portal-statement portal)))))
      (let ((ast (extended-statement-ast (extended-portal-statement portal))))
        (recovery-check-statement ast)
        (when (or (concurrent-index-ddl-p ast) (eq (getf ast :type) :vacuum))
          (return-from extended-apply-execute
            (if (eq (getf ast :type) :vacuum)
                (extended-execute-vacuum stream state ast)
                (extended-execute-concurrent-index stream state ast)))))
      (when (eq (backend-state *backend*) :idle)
        (begin-query-transaction)
        (setf (extended-query-state-implicit-p state) t))
      (let* ((*procedural-wire-portal* (unless (extended-query-state-executed-in-cycle-p state) portal))
             (completed
               (cond
                 ((extended-portal-select-p portal)
                  (let ((*buffered-select-stream* stream))
                    (execute-select-portal stream portal limit)))
                 ((eq :fetch-cursor (getf (extended-statement-ast (extended-portal-statement portal)) :type))
                  (execute-extended-fetch stream portal
                                          (extended-statement-ast (extended-portal-statement portal)) limit))
                 ((eq :show (getf (extended-statement-ast (extended-portal-statement portal)) :type))
                  (execute-extended-show stream portal limit))
                 ((eq :explain (getf (extended-statement-ast (extended-portal-statement portal)) :type))
                  (with-portal-failure-guard
                      ((setf (extended-portal-explain-failed-p portal) t
                             (extended-portal-explain-output portal) nil))
                    (execute-extended-explain stream portal limit)))
                 ((eq :call (getf (extended-statement-ast (extended-portal-statement portal)) :type))
                  (with-portal-failure-guard
                      ((setf (extended-portal-call-failed-p portal) t))
                    (execute-extended-call stream portal name limit)))
                 ((extended-portal-returns-rows-p portal)
                  (extended-execute-dml-portal stream portal limit))
                 (t
                  (when (extended-portal-executed-p portal)
                    (ereport "55000" "portal already executed"))
                  (let* ((statement (extended-portal-statement portal))
                         (ast (extended-statement-ast statement))
                         (*statement-command-start-advance-p* nil))
                    (if (or (extended-catalog-ddl-p ast)
                            (member (getf ast :type) '(:do :copy-from :declare-cursor
                                                       :move-cursor :deallocate :set :reset :analyze)))
                        (with-prepared-statement-bindings
                            (statement
                             :values (extended-portal-values portal)
                             :routine-bindings-form
                             (when (eq (getf ast :type) :declare-cursor)
                               (extended-statement-routine-bindings statement)))
                          (prog1 (execute-statement stream ast
                                                    :require-staged-ddl-p (extended-catalog-ddl-p ast))
                            (when *prepared-routine-bindings*
                              (publish-extended-prepared-analysis statement))))
                        (let ((execution (extended-dml-execution-for portal)))
                          (unless execution
                            (ereport "55000" "portal has no initialized DML execution"))
                          (call-with-query-execution-owner
                           (extended-dml-execution-owner execution)
                           (lambda ()
                             (let ((*dml-bound-preparation*
                                     (cons ast (extended-dml-execution-prepared execution))))
                               (call-with-extended-dml-observation
                                execution (lambda () (execute-statement stream ast)))))))))
                  t))))
        (setf (extended-portal-executed-p portal) t
              (extended-query-state-executed-in-cycle-p state) t)
        (when completed
          (incf (backend-command-id *backend*))
          (clear-statement-timeout))
        completed))))

(defun extended-apply-describe (stream state operation)
  (destructuring-bind (kind target name) operation
    (declare (ignore kind))
    (multiple-value-bind (columns returns-rows-p)
        (case target
          (#\S (let ((statement (gethash name (extended-query-state-statements state))))
                 (unless statement (ereport "26000" "prepared statement does not exist"))
                 (when (and (eq (backend-state *backend*) :aborted)
                            (extended-statement-returns-rows-p statement))
                   (ereport "25P02" "current transaction is aborted, commands ignored until end of transaction block"))
                 (with-backend-message (stream #\t response)
                   (payload-push-u16 response (length (extended-statement-types statement)))
                   (loop for type across (extended-statement-types statement)
                         do (payload-push-u32 response
                                              (if (extended-statement-ast statement) (type-oid type) type))))
                 (when (extended-statement-returns-rows-p statement)
                   (with-prepared-statement-bindings (statement :publish-p t)
                     (values (extended-check-result-signature
                              statement (extended-statement-result-columns (extended-statement-ast statement))) t)))))
          (#\P (let ((portal (gethash name (extended-query-state-portals state))))
                 (unless portal (ereport "34000" "portal \"~a\" does not exist" name))
                 (when (and (eq (backend-state *backend*) :aborted) (extended-portal-returns-rows-p portal))
                   (ereport "25P02" "current transaction is aborted, commands ignored until end of transaction block"))
                 (values (extended-portal-result-columns portal) (extended-portal-returns-rows-p portal))))
          (otherwise (ereport "08P01" "invalid describe target")))
      (if returns-rows-p (send-row-description stream columns) (write-message stream #\n #())))))

(defun extended-apply-operation (stream operation payload)
  (let ((state *extended-query-state*))
    (case (first operation)
      (:parse (extended-apply-parse stream state operation))
      (:bind (extended-apply-bind stream state operation payload))
      (:execute (extended-apply-execute stream state operation))
      (:describe (extended-apply-describe stream state operation))
      (:close
       (destructuring-bind (kind target name) operation
         (declare (ignore kind))
         (case target
           (#\S (remhash name (extended-query-state-statements state)))
           (#\P (extended-drop-portal state name))
           (otherwise (ereport "08P01" "invalid close target")))
         (write-message stream #\3 #())))
      (:sync
       ;; Commit retires portals before releasing transaction resources.
       ;; An idle Sync can still have portals to drop after error recovery.
       (cond ((extended-query-state-implicit-p state)
              (let ((commit-p (eq (backend-state *backend*) :in-progress)))
                (when commit-p (commit-transaction))
                (setf (extended-query-state-implicit-p state) nil)
                (unless commit-p (extended-clear-portals-for-backend *backend*))))
             ((eq (backend-state *backend*) :idle)
              (extended-clear-portals-for-backend *backend*))
             ((eq (backend-state *backend*) :in-progress)
              ;; Advance even if the portal was suspended or closed.
              (advance-used-backend-command-id)))
       (setf (extended-query-state-ignore-until-sync state) nil
             (extended-query-state-in-cycle-p state) nil
             (extended-query-state-executed-in-cycle-p state) nil)
       (send-ready-for-query stream (transaction-status-char)))
      (:flush (force-output stream)))))
