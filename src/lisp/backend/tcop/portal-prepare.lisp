;;;; Statement planning, signatures and portal SELECT initialization.

(in-package #:pg)

(defun extended-type-from-oid (oid)
  (or (sql-type-from-oid oid)
      (ereport "0A000" "unsupported parameter type OID ~a" oid)))

(defun extended-select-result-formats (formats columns)
  (let ((count (length columns)) (nformats (length formats)))
    (unless (or (<= nformats 1) (= nformats count))
      (ereport "08P01" "invalid result format count"))
    (let ((result (make-array count)))
      (loop for column in columns for index from 0
            for remaining = formats then (rest remaining)
            for format = (case nformats (0 0) (1 (first formats)) (otherwise (first remaining)))
            do (unless (or (= format 0) (and (= format 1)
                                             (let* ((oid (result-column-type-oid column))
                                                    (type (or (sql-type-from-oid oid)
                                                              (when (sql-composite-row-type-by-oid oid) :record)
                                                              (extended-type-from-oid oid))))
                                               ;; C resolves the scalar ACL sender when the first row is emitted.
                                               (or (eq type :aclitem) (extended-binary-output-format type)))))
                 (ereport "0A000" "unsupported binary result format"))
               (setf (aref result index) format
                     (result-column-format column) format))
      result)))

(defun extended-catalog-ddl-p (ast)
  "Recognize catalog utilities resolved by the executor at Execute."
  (or (role-change-statement-p ast)
      (member (getf ast :type)
              '(:create-function :alter-function :drop-function :comment-function :language-acl :table-acl :create-table :drop-table :alter-table
                :create-view :drop-view :create-index :drop-index))))

(defun validate-declare-cursor-options (ast)
  (let ((options (getf ast :options)))
    (when (and (member :scroll options) (member :no-scroll options))
      (ereport "42P11" "cannot specify both SCROLL and NO SCROLL"))
    (when (and (member :asensitive options) (member :insensitive options))
      (ereport "42P11" "cannot specify both ASENSITIVE and INSENSITIVE"))))

(defun find-sql-cursor (name)
  (let* ((state (or *extended-query-state* (extended-query-state-for-backend *backend*)))
         (portal (gethash name (extended-query-state-portals state))))
    (unless (and portal (extended-portal-sql-cursor-p portal))
      (ereport "34000" "cursor \"~a\" does not exist" name))
    portal))

(defun extended-select-result-columns (ast &optional register-p)
  "Plan result columns and optionally retain relation readers for the transaction."
  (let ((*inline-from-sql-set-routines-p* nil)
        (*use-portal-routine-catalog* t))
    (with-partition-plan-retry (check)
      (multiple-value-bind (plan targets columns) (prepare-select-result ast)
        (declare (ignore targets))
        (let ((relations (getf (query-plan-prepared plan) :relations)))
          (when (and register-p relations)
            (with-registered-select-relations (registered relations #'check)
              (declare (ignore registered)))))
        columns))))

(defun extended-statement-returns-rows-p (statement)
  (let ((ast (extended-statement-ast statement)))
    (or (member (getf ast :type) '(:select :fetch-cursor :show :explain))
        (and (eq (getf ast :type) :call) (extended-statement-result-signature statement))
        (not (null (getf ast :returning))))))

(defun extended-statement-result-columns (ast &optional register-p bound-call)
  ;; Prepare DML even without RETURNING so Parse validates the statement. For
  ;; RETURNING, derive result columns through the same analysis used by execution.
  (when (extended-catalog-ddl-p ast)
    (return-from extended-statement-result-columns nil))
  (case (getf ast :type)
    (:select (extended-select-result-columns ast register-p))
    (:explain
     (extended-select-result-columns (getf ast :statement) register-p)
     (list (explain-result-column ast)))
    (:show
     (let ((name (string-downcase (getf ast :name))))
       (unless (string= name "all") (sql-setting-value name))
       (show-result-columns name)))
    (:fetch-cursor
     (loop for column in (extended-portal-result-columns (find-sql-cursor (getf ast :name)))
           for copy = (copy-result-column column)
           do (setf (result-column-format copy) 0)
           collect copy))
    (:declare-cursor
     (validate-declare-cursor-options ast)
     (extended-select-result-columns (getf ast :query) register-p)
     nil)
    (:call
     (mapcar #'target->result-column
             (procedure-result-targets (getf (cdddr (or bound-call (prepare-call-statement ast))) :fields))))
    ((:do :move-cursor :deallocate :set :reset) nil)
    (:copy-from (copy-from-target ast) nil)
    (otherwise
     (let ((prepared (plan-dml-subqueries (analyze-dml-subqueries ast :defer-inference-p t))))
       (mapcar #'target->result-column (getf prepared :returning))))))

(defun extended-result-signature (columns)
  "Match C equalRowTypes for supported scalar result attributes."
  (mapcar (lambda (column) (list (result-column-name column)
                                 (result-column-type-oid column)
                                 (result-column-typmod column)))
          columns))

(defun extended-check-result-signature (statement columns)
  (unless (equal (extended-statement-result-signature statement)
                 (extended-result-signature columns))
    (ereport "0A000" "cached plan must not change result type"))
  columns)

(defun tracked-point-syntax (ast)
  "Keep the deferred text renderer out of a cached literal template.
Only plain point probes vary a single leaf whose analyzed type survives
template validation. The caller retains the current message for reporting."
  (let* ((syntax (simple-statement-syntax ast))
         (qual (getf syntax :where)))
    (when (and (eq (first qual) :binop) (equal (second qual) "=")
               (eq (first (third qual)) :column) (eq (first (fourth qual)) :const))
      (if (eq (first syntax) :normalized-statement-text) (cddr syntax) syntax))))

(defun attach-select-observation (execution ast query-id store toplevel &optional ticks)
  "Keep query identity with the plan and all timing, rows and resources with the portal."
  (setf (extended-select-execution-queryid execution) query-id
        (extended-select-execution-observation execution)
        (begin-planned-statement-observation
         store toplevel query-id ticks (getf ast :normalized-statement-text))))

(defun prepare-observed-select-result (ast execution cache generation)
  "Fingerprint before parameterization. Like pgss_ExecutorStart, attach a
fresh execution observation even when the validated plan carries the ID.
Keep actual planning and its timing when planning statistics are requested."
  (multiple-value-bind (store toplevel) (statement-tracking-store)
    (let* ((observe (and *backend* *statement-statistics-store*))
           (timing (and store (statement-track-planning-p)))
           (syntax (and (not timing) (simple-scan-eligible-p cache)
                        (if observe (tracked-point-syntax ast) (simple-statement-syntax ast)))))
      (when (and syntax (or (not observe) (and (car cache) (simple-scan-plan-queryid (car cache)))))
        (multiple-value-bind (plan targets columns simple admitted)
            (match-simple-scan-template syntax cache generation)
          (when plan
            (when observe (attach-select-observation execution ast (simple-scan-plan-queryid simple) store toplevel))
            (return-from prepare-observed-select-result
              (values plan targets columns simple admitted)))))
      (with-statement-planning ((prepared (multiple-value-call #'bind-select-portal-inline-routines
                                            (prepare-select (or syntax ast) t)))
                                (query-id (when observe (statement-select-fingerprint prepared)))
                                ((plan targets columns simple admitted)
                                 (multiple-value-bind (index operand value parameter literal)
                                     (and syntax (simple-scan-index syntax prepared (car cache)))
                                   (if index
                                       (prepare-simple-scan-result syntax prepared cache generation index
                                                                   operand value parameter literal query-id)
                                       (prepare-select-result ast prepared))))
                                ticks timing)
        (when observe (attach-select-observation execution ast query-id store toplevel ticks))
        (values plan targets columns simple admitted)))))

(defun call-with-extended-select-plan (statement execution bind-p function &optional simple-cache)
  "Call FUNCTION with plan, targets, columns and registered relations.
On reuse the fifth argument is the validated scan. FUNCTION returns the
portal columns and formats. Keep the first successful binding read-only."
  (declare (dynamic-extent function))
  (let* ((ast (extended-statement-ast statement))
         (cacheable (and bind-p (or (not *statement-statistics-store*) (not (statement-track-planning-p)))
                         (not *query-plan-instrumentation-p*)
                         (not (backend-catalog-transaction *backend*))))
         (cached (and cacheable (extended-statement-parameter-scan statement))))
    (when (and cached (or (not *statement-statistics-store*) (extended-parameter-scan-queryid cached)))
      ;; Failed registration or result setup must leave a cold retry.
      (setf (extended-statement-parameter-scan statement) nil)
      (multiple-value-bind (columns reused-p) (call-with-query-execution-owner-context
                                               (extended-select-execution-owner execution)
                                               (lambda () (call-with-current-parameter-scan cached function)) t)
        (when reused-p
          (when *statement-statistics-store*
            (multiple-value-bind (store toplevel) (statement-tracking-store)
              (attach-select-observation execution ast (extended-parameter-scan-queryid cached) store toplevel)))
          (setf (extended-statement-parameter-scan statement) cached)
          (return-from call-with-extended-select-plan columns))))
    ;; ANALYZE can publish while readers run. Never label an old plan with
    ;; the generation observed after planning or snapshot acquisition.
    (with-query-execution-owner ((extended-select-execution-owner execution))
      (with-partition-plan-retry (check generation)
        (multiple-value-bind (plan targets columns simple-plan admitted)
            (prepare-observed-select-result ast execution simple-cache generation)
          ;; A validated literal can reuse the same admission checks
          ;; as Bind. The connection cache is empty until registration succeeds.
          (when admitted
            (multiple-value-bind (result reused-p)
                (call-with-current-parameter-scan admitted function simple-plan)
              (when reused-p
                (setf (car simple-cache) simple-plan (cdr simple-cache) admitted)
                (return-from call-with-extended-select-plan result))))
          (call-with-admitted-select-plan
           plan (lambda (relations)
                  (multiple-value-bind (bound-columns formats) (funcall function plan targets columns relations)
                    ;; Admission may downgrade an index scan. Never publish that plan.
                    (when (and simple-plan (eql generation *catalog-durable-generation*)
                               (eq (simple-scan-plan-index simple-plan) (select-reader-index (first relations))))
                      (setf (cdr simple-cache)
                            (capture-admitted-parameter-scan plan relations generation bound-columns formats)
                            (car simple-cache) simple-plan))
                    (when (and cacheable (reusable-parameter-scan-p ast relations (query-plan-prepared plan)))
                      (setf (extended-statement-parameter-scan statement)
                            (capture-admitted-parameter-scan plan relations generation bound-columns formats
                                                             (extended-select-execution-queryid execution))))
                    bound-columns))
           :partition-check #'check))))))

(defun extended-bind-scan-columns (statement columns codes cached)
  "Share the checked row description for default text output.
C keeps PortalSetResultFormat separate from the tuple descriptor. Here the
format setter also writes each column, so explicit codes need private copies.
Only a revalidated scan can reuse the signature checked at its first Bind."
  (cond ((null cached) (extended-check-result-signature statement columns))
        ((and (null codes) (every #'zerop (extended-parameter-scan-formats cached)))
         (return-from extended-bind-scan-columns
           (values columns (extended-parameter-scan-formats cached))))
        (t (setf columns (mapcar #'copy-result-column columns))))
  (values columns (extended-select-result-formats codes columns)))

(defun extended-initialize-select-portal (portal &key snapshot result-format-codes admitted)
  "Prepare a SELECT portal and return its result columns.
The owner retains the plan, relations and snapshot until the portal closes.
SNAPSHOT is the active simple-query snapshot. Otherwise start the snapshot
for an extended-protocol portal and validate its result against Parse.
ADMITTED carries a simple lookup that needs the general iterator after
its reader registration and RowDescription have already completed."
  (assert (or (not admitted) snapshot))
  (let* ((root-p (and snapshot (not admitted)
                      (null *query-execution-owner*) (null *plpgsql-routine*)
                      (zerop *sql-routine-call-depth*)))
         (statement (extended-portal-statement portal))
         (owner (make-extended-portal-execution-owner portal :suppress-datum-origins t
                                                             :defer-temp-p (and (null snapshot) (extended-statement-parameter-scan statement))))
         (execution (make-extended-select-execution :owner owner)))
    (with-extended-portal-initialization (portal execution)
      (if snapshot
          (query-execution-owner-pin-snapshot owner snapshot)
          (recovery-check-statement (extended-statement-ast statement)))
      (flet ((install (plan targets columns relations &optional cached)
               (setf (extended-select-execution-plan execution) plan
                     (extended-select-execution-targets execution) targets
                     (query-execution-owner-binding owner '*subquery-registered-relations*) relations)
               (when (or (not snapshot) (and root-p (fresh-partition-snapshot-p relations)))
                 ;; The outer statement still protects the planning snapshot.
                 (when snapshot
                   (release-snapshot-registration (query-execution-owner-snapshot-registration owner)))
                 (query-execution-owner-acquire-snapshot
                  owner (lambda (registration) (statement-start registration nil))))
               (unless snapshot
                 (multiple-value-bind (bound-columns formats)
                     (extended-bind-scan-columns statement columns result-format-codes cached)
                   (setf columns bound-columns
                         (extended-portal-result-columns portal) columns
                         (extended-portal-result-formats portal) formats
                         (query-execution-owner-binding owner '*select-result-formats*) formats)))
               ;; The reusable scan has one physical table and no lazy child plans
               ;; with additional tables, so retain that table directly.
               (if cached
                   (progn
                     (unless admitted
                       (setf (extended-select-execution-terminal-rescan execution)
                             (extended-parameter-scan-terminal-rescan cached)))
                     (setf (query-execution-owner-binding owner '*query-executor-tables*)
                           (list (getf (first relations) :table))))
                   (retain-query-plan-executor-tables plan relations))
               (values columns (extended-portal-result-formats portal))))
        (declare (dynamic-extent #'install))
        (if admitted
            ;; A singleton probe already described this result and holds the readers.
            (let ((plan (extended-parameter-scan-plan admitted)))
              (install plan (getf (query-plan-prepared plan) :targets)
                       (extended-parameter-scan-columns admitted)
                       (extended-parameter-scan-relations admitted) admitted))
            (call-with-extended-select-plan
             statement execution (null snapshot) #'install
             (and snapshot (not (extended-portal-sql-cursor-p portal)) (simple-scan-cache-slot (extended-statement-ast statement)))))))))
