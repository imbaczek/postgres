;;;; exec_routine_ddl.lisp -- Routine definitions, invocation, and staged routine DDL.

(in-package #:pg)

(defun routine-ddl-schema (reference)
  "Resolve the creation namespace using the supported schema search path."
  (if (sql-relation-name-p reference)
      (let ((schema (sql-relation-name-schema reference)))
        (unless (string= schema "public")
          (ereport "0A000" "routine creation in schema \"~a\" is not supported" schema))
        schema)
      (progn (ensure-sql-creation-schema) "public")))

(defun check-routine-owner (routine)
  (unless (or (string= (current-user-name) (pg-routine-owner routine))
              (string= (current-user-name) "postgres"))
    (ereport "42501" "must be owner of function ~a" (pg-routine-name routine))))

(defun check-routine-input-parameters (parameters)
  (let ((names (make-hash-table :test #'equal))
        (has-defaults-p nil))
    (loop for parameter in parameters
          for name = (first parameter)
          for default = (third parameter)
          do (when name
               (when (gethash name names)
                 (ereport "42P13" "parameter name \"~a\" used more than once" name))
               (setf (gethash name names) t))
             (cond (default
                    (setf has-defaults-p t)
                    (let ((*query-parameter-types* nil)
                          (*sql-routine-parse-context* nil)
                          (*defining-persistent-expression-p* t))
                      (validate-stored-expression default :default)
                      (coerce-common-expression (analyze-expr default nil) (second parameter))))
                   (has-defaults-p
                    (ereport "42P13" "input parameters after one with a default value must also have defaults"))))))

(defun check-scalar-routine-replacement (prior ast)
  (unless (getf ast :replace)
    (ereport "42723" "function \"~a\" already exists with same argument types" (pg-routine-name prior)))
  (check-routine-owner prior)
  (unless (and (eq (pg-routine-result-type prior) (getf ast :result-type))
               (eq (pg-routine-returns-set-p prior) (getf ast :returns-set-p))
               (or (not (eq :record (pg-routine-result-type prior)))
                   (equal (pg-routine-result-fields prior) (getf ast :result-fields))))
    (ereport "42P13" "cannot change return type of existing function"))
  (loop for old in (pg-routine-argument-names prior)
        for (new) in (getf ast :parameters)
        when (and old (not (equal old new)))
          do (ereport "42P13" "cannot change name of input parameter \"~a\"" old))
  (when (loop for old in (pg-routine-argument-defaults prior)
              for parameter in (getf ast :parameters)
                thereis (and old (null (third parameter))))
    (ereport "42P13" "cannot remove parameter defaults from existing function")))

(defun parse-scalar-sql-routine-statements (source)
  "Check admitted statement kinds and the presence of a result-producing final statement."
  (let ((statements (parse-statements source)))
    (unless statements (ereport "42P13" "empty function body"))
    (dolist (statement statements)
      (unless (member (getf statement :type) '(:select :insert :update :delete))
        (ereport "0A000" "statement type ~a is not supported in a SQL function"
                 (getf statement :type))))
    (let ((last (car (last statements))))
      (unless (or (eq (getf last :type) :select) (getf last :returning))
        (ereport "42P13" "function's final statement must be SELECT or have RETURNING")))
    statements))

(defun prepare-scalar-sql-routine-ddl (transaction ast &optional (check-body-p t))
  "Build a detached routine descriptor and parse its body when requested."
  (let* ((reference (getf ast :name))
         (schema (routine-ddl-schema reference))
         (name (sql-relation-base-name reference))
         (parameters (getf ast :parameters))
         (types (mapcar #'second parameters))
         (signature (list schema name types))
         (prior (catalog-transaction-lookup transaction :routine signature))
         (options (getf ast :options))
         (source (cdr (assoc :source options)))
         (language-name (cdr (assoc :language options)))
         (language (cond ((equal language-name "sql") :sql)
                         ((equal language-name "plpgsql") :plpgsql))))
    (unless language-name (ereport "42P13" "no language specified"))
    (unless language (ereport "0A000" "routine language \"~a\" is not supported" language-name))
    (when (and (eq language :plpgsql) (getf ast :returns-set-p))
      (ereport "0A000" "set-returning stored PL/pgSQL routines are not supported"))
    (unless source (ereport "42P13" "no function body specified"))
    (check-routine-input-parameters parameters)
    (let* ((fields (getf ast :result-fields))
           (duplicate (loop for (field) in fields
                            for tail on (cdr fields)
                            when (member field tail :key #'first :test #'equal)
                              return field)))
      (when duplicate
        (ereport "42P13" "parameter name \"~a\" used more than once" duplicate)))
    (when prior (check-scalar-routine-replacement prior ast))
    (let ((statements (when check-body-p
                        (ecase language
                          (:sql (parse-scalar-sql-routine-statements source))
                          (:plpgsql (compile-do-source source))))))
      (values (make-pg-routine :oid (if prior (pg-routine-oid prior) (allocate-oid))
                               :schema schema :name name :argument-types types
                               :argument-names (mapcar #'first parameters)
                               :argument-defaults (mapcar #'third parameters)
                               :result-type (getf ast :result-type)
                               :result-fields (getf ast :result-fields)
                               :returns-set-p (getf ast :returns-set-p)
                               :language language :source source
                               :owner (if prior (pg-routine-owner prior) (current-user-name))
                               :generation (if prior (1+ (pg-routine-generation prior)) 0)
                               :volatility (or (cdr (assoc :volatility options)) :volatile)
                               :strict-p (cdr (assoc :strict options)))
              statements))))

(defun find-routine-to-drop (transaction reference specified-p types)
  "Resolve a DROP target by signature or require a unique visible overload."
  (let* ((name (sql-relation-base-name reference))
         (schemas (if (sql-relation-name-p reference)
                      (list (sql-relation-name-schema reference))
                      (effective-sql-search-path))))
    (if specified-p
        (loop for schema in schemas
                thereis (catalog-transaction-lookup transaction :routine (list schema name types)))
        (let ((map (catalog-transaction-merged-name-map transaction :routine))
              (visible (make-hash-table :test #'equal))
              (result nil))
          (dolist (schema schemas result)
            (maphash (lambda (key routine)
                       (when (and (equal schema (first key)) (equal name (second key))
                                  (not (gethash (third key) visible)))
                         (when result (ereport "42725" "function name \"~a\" is not unique" name))
                         (setf (gethash (third key) visible) t result routine)))
                     map))))))

(defun collect-sql-routines-to-drop (transaction ast missing)
  "Resolve and check ownership of each DROP FUNCTION target."
  (declare (dynamic-extent missing))
  (let (routines)
    (dolist (signature (getf ast :signatures))
      (destructuring-bind (reference specified-p types) signature
        (let ((routine (find-routine-to-drop transaction reference specified-p types))
              (name (sql-relation-base-name reference)))
          (cond (routine (pushnew routine routines))
                ((getf ast :if-exists) (funcall missing name))
                (t (ereport "42883" "function \"~a\" does not exist" name))))))
    (mapc #'check-routine-owner routines)
    routines))

(defvar *sql-routine-call-depth* 0)

(defun scalar-routine-source-type (targets result-type)
  "Validate a scalar SQL result descriptor and return its input type."
  (let ((source-type (getf (first targets) :type)))
    (unless (and targets (null (rest targets))
                 (sql-assignment-coercion-p source-type result-type))
      (ereport "42P13" "return type mismatch in function declared to return ~a" result-type))
    source-type))

(defun evaluate-scalar-routine-select (statement result-type)
  "Read the first result row and close the plan, including on an early return."
  (let* ((plan (plan-select-query statement))
         (targets (getf (query-plan-prepared plan) :targets))
         (source-type (scalar-routine-source-type targets result-type)))
    (call-with-admitted-select-plan
     plan (lambda (relations)
            (map-query-plan-rows
             plan relations
             (lambda (row)
               (return-from evaluate-scalar-routine-select
                 (sql-cast-value (copy-subquery-value (aref (car row) 0))
                                 source-type result-type -1))))))
    +null+))

(defun scalar-routine-dml-executor (statement)
  (case (getf statement :type)
    (:insert #'exec-insert)
    (:update #'exec-update)
    (:delete #'exec-delete)))

(defun call-with-sql-routine-statement (routine function)
  "Stable routines retain the caller snapshot; volatile statements get a fresh command ID."
  (declare (dynamic-extent function))
  (if (and *backend* (eq (pg-routine-volatility routine) :volatile))
      (call-with-fresh-routine-snapshot function)
      (funcall function)))

(defun execute-scalar-routine-dml (executor statement result-type)
  "Execute mutations completely and keep at most the first returned value."
  (when (backend-transaction-read-only-p)
    (ereport "25006" "cannot execute write statement in a read-only transaction"))
  (let* ((returning (getf statement :returning))
         (result +null+)
         (*defer-command-complete-p* t)
         (*deferred-command-completes* nil)
         (*select-suppress-description* nil)
         (*wal-row-page-write-p* t)
         (*dml-returning-spool* (when returning (make-query-row-spool)))
         (*dml-returning-receiver*
           (when returning
             (lambda (spool targets tag)
               (declare (ignore tag))
               (when result-type
                 (let ((source-type (scalar-routine-source-type targets result-type)))
                   (block first-row
                     (map-query-row-spool
                      spool (lambda (row index)
                              (declare (ignore index))
                              (setf result (sql-cast-value (copy-subquery-value (aref row 0))
                                                           source-type result-type -1))
                              (return-from first-row nil))))))))))
    (unwind-protect
         (progn
           (note-backend-command-id-used)
           (funcall executor nil statement)
           result)
      (when *dml-returning-spool* (close-query-row-spool *dml-returning-spool*)))))

(defun execute-sql-routine-statement (routine statement result-type)
  (call-with-sql-routine-statement
   routine
   (lambda ()
     (let ((executor (scalar-routine-dml-executor statement)))
       (cond
         (executor
          (unless (eq (pg-routine-volatility routine) :volatile)
            (ereport "0A000" "~a is not allowed in a non-volatile function" (getf statement :type)))
          (execute-scalar-routine-dml executor statement result-type))
         (result-type (evaluate-scalar-routine-select statement result-type))
         (t (exec-perform statement)))))))

(defun evaluate-scalar-sql-routine (routine arguments)
  "Execute a scalar SQL function in the caller's statement and transaction."
  (when (and (pg-routine-strict-p routine) (find +null+ arguments))
    (return-from evaluate-scalar-sql-routine +null+))
  (when (>= *sql-routine-call-depth* 64)
    (ereport "54001" "SQL routine stack depth limit exceeded"))
  (detach-select-index-scans)
  (let* ((*plpgsql-execution-p* nil)
         (*select-index-scans* nil)
         (*select-index-lease-domain* nil)
         (*select-index-lease-groups* nil)
         (*sql-routine-call-depth* (1+ *sql-routine-call-depth*))
         (*sql-routine-parse-context* routine)
         (*query-parameter-types* (coerce (pg-routine-argument-types routine) 'vector))
         (*query-parameter-values* (coerce arguments 'vector))
         (*subquery-execution-active-p* nil)
         (statements (parse-scalar-sql-routine-statements (pg-routine-source routine))))
    (loop for (statement . rest) on statements
          for result-type = (unless rest (pg-routine-result-type routine))
          for value = (execute-sql-routine-statement routine statement result-type)
          unless rest return value)))

(defun evaluate-stored-scalar-routine (routine arguments)
  (ecase (pg-routine-language routine)
    (:sql (evaluate-scalar-sql-routine routine arguments))
    (:plpgsql
     (when (and (pg-routine-strict-p routine) (find +null+ arguments))
       (return-from evaluate-stored-scalar-routine +null+))
     (when (>= *sql-routine-call-depth* 64)
       (ereport "54001" "SQL routine stack depth limit exceeded"))
     (detach-select-index-scans)
     (let ((*select-index-scans* nil)
           (*select-index-lease-domain* nil)
           (*select-index-lease-groups* nil)
           (*sql-routine-call-depth* (1+ *sql-routine-call-depth*)))
       (run-plpgsql-block nil (compile-do-source (pg-routine-source routine)) routine arguments)))))

(defun require-routine-set-select (statement)
  (unless (eq (getf statement :type) :select)
    (ereport "0A000" "set-returning SQL routines require a final SELECT")))

(defun routine-set-source-types (targets routine)
  (let ((fields (pg-routine-result-fields routine)))
    (if (rest fields)
        (progn
          (unless (and (= (length targets) (length fields))
                       (every (lambda (target field)
                                (sql-assignment-coercion-p (getf target :type) (second field)))
                              targets fields))
            (ereport "42P13" "return type mismatch in function declared to return a table"))
          (mapcar (lambda (target) (getf target :type)) targets))
        (list (scalar-routine-source-type targets (pg-routine-result-type routine))))))

(defun coerce-routine-set-row (row source-types routine)
  (let ((fields (pg-routine-result-fields routine)))
    (if (rest fields)
        (make-sql-record :fields fields
                         :values (map 'vector
                                      (lambda (value source field)
                                        (sql-cast-value (copy-subquery-value value) source (second field) -1))
                                      row source-types fields))
        (sql-cast-value (copy-subquery-value (aref row 0))
                        (first source-types) (pg-routine-result-type routine) -1))))

(defun prepare-routine-set-query (owner routine statements)
  "Run preceding statements, then register the final SELECT for resumable pulls."
  (call-with-query-execution-owner
   owner
   (lambda ()
     (loop for (statement . rest) on statements while rest
           do (let ((*subquery-execution-active-p* nil))
                (execute-sql-routine-statement routine statement nil)))
     (when (eq (pg-routine-volatility routine) :volatile)
       (let ((outer-snapshot (backend-snapshot *backend*))
             (*statement-snapshot-override* nil))
         (unwind-protect
              (query-execution-owner-acquire-snapshot
               owner (lambda (registration) (statement-start registration t)))
           (setf (backend-snapshot *backend*) outer-snapshot))))
     (let* ((plan (plan-select-query (car (last statements))))
            (targets (getf (query-plan-prepared plan) :targets))
            (source-types (routine-set-source-types targets routine)))
       (call-with-admitted-select-plan
        plan (lambda (relations)
               (setf (query-execution-owner-binding owner '*subquery-registered-relations*) relations)
               (retain-query-plan-executor-tables plan relations)))
       (values plan source-types)))))

(defun pull-routine-set-row (owner plan iterator source-types routine)
  (detach-select-index-scans)
  (call-with-query-execution-owner
   owner
   (lambda ()
     (let ((relations *subquery-registered-relations*))
       (call-with-select-index-lease-domain
        (query-plan-index-relfilenodes plan relations)
        (lambda ()
          (let ((*iterator-index-scan-domain-p* t)
                (suspend-p nil))
            (unwind-protect
                 (progn
                   (unless (car iterator)
                     (setf (car iterator) (make-resumable-query-plan-iterator plan relations)))
                   (multiple-value-bind (row present) (sql-iterator-next (car iterator))
                     (when present
                       (let ((value (coerce-routine-set-row (car row) source-types routine)))
                         (detach-select-index-scans)
                         (setf suspend-p t)
                         (values value t)))))
              (unless suspend-p
                ;; An active borrowed cursor must close before the lease group unwinds.
                (sb-sys:without-interrupts
                  (unwind-protect
                       (sb-sys:with-local-interrupts (close-query-execution-owner owner))
                    (setf *select-index-scans*
                          (delete-if #'select-index-scan-borrowed-lease-p
                                     *select-index-scans*)))))))))))))

(defun make-stored-routine-set-iterator (routine arguments)
  "Own the body snapshot, plan and iterators across suspended outer pulls."
  (when (and (pg-routine-strict-p routine) (find +null+ arguments))
    (return-from make-stored-routine-set-iterator
      (make-sql-iterator (lambda () (values nil nil)))))
  (when (>= *sql-routine-call-depth* 64)
    (ereport "54001" "SQL routine stack depth limit exceeded"))
  (let* ((statements (parse-scalar-sql-routine-statements (pg-routine-source routine)))
         (depth (1+ *sql-routine-call-depth*)))
    (require-routine-set-select (car (last statements)))
    (detach-select-index-scans)
    (let ((owner nil) (complete nil))
      (unwind-protect
           (progn
             (setf owner
                   (make-query-execution-owner
                    :bindings
                    (list (cons '*query-parameter-types* (coerce (pg-routine-argument-types routine) 'vector))
                          (cons '*query-parameter-values* (coerce arguments 'vector))
                          (cons '*datum-origin-capture* nil))))
             (unless (eq (pg-routine-volatility routine) :volatile)
               (query-execution-owner-pin-snapshot owner *current-snapshot*))
             (let ((*plpgsql-execution-p* nil)
                   (*sql-routine-parse-context* routine)
                   (*sql-routine-call-depth* depth))
               (multiple-value-bind (plan source-types) (prepare-routine-set-query owner routine statements)
                 (let ((iterator (list nil)))
                   (prog1
                       (make-sql-iterator
                        (lambda ()
                          (let ((*plpgsql-execution-p* nil)
                                (*sql-routine-parse-context* routine)
                                (*sql-routine-call-depth* depth))
                            (pull-routine-set-row owner plan iterator source-types routine)))
                        (lambda ()
                          ;; A suspended body has detached its own scans. The
                          ;; caller can hold unrelated leases when it closes it.
                          (let ((*btree-read-leases* nil))
                            (close-query-execution-owner owner))))
                     (setf complete t))))))
        (when (and owner (not complete)) (close-query-execution-owner owner))))))

(defun admit-staged-routine-ddl (transaction)
  (admit-staged-catalog-change transaction)
  (when (or *applying-transaction-ddl* (catalog-transaction-capture-ddl-p transaction))
    (ereport "0A000" "routine DDL is unsupported during logical capture")))

(defun validate-scalar-sql-routine-body (routine statements)
  "Analyze the body without running it, including a recursive reference."
  (when (pg-routine-returns-set-p routine)
    (require-routine-set-select (car (last statements))))
  (let ((*validating-sql-routine* routine)
        (*sql-routine-parse-context* routine)
        (*query-parameter-types* (coerce (pg-routine-argument-types routine) 'vector)))
    (loop for (statement . rest) on statements
          for select-p = (eq (getf statement :type) :select)
          for analyzed = (if select-p (prepare-select statement)
                             (analyze-dml-subqueries statement))
          unless rest
            do (let ((targets (getf analyzed (if select-p :targets :returning))))
                 (if (pg-routine-returns-set-p routine)
                     (routine-set-source-types targets routine)
                     (scalar-routine-source-type targets (pg-routine-result-type routine))))))
  routine)

(defun exec-stage-create-function (stream ast)
  (let ((transaction (begin-catalog-ddl)))
    (multiple-value-bind (routine statements)
        (with-write-catalog-locks
          (admit-staged-routine-ddl transaction)
          (prepare-scalar-sql-routine-ddl
           transaction ast (not (equal "off" (session-extra-setting-value "check_function_bodies")))))
      (when statements
        (ecase (pg-routine-language routine)
          (:sql (validate-scalar-sql-routine-body routine statements))
          (:plpgsql (validate-plpgsql-block statements routine))))
      (with-write-catalog-locks
        (catalog-transaction-stage transaction :routine (pg-routine-signature routine) routine))))
  (send-command-complete stream "CREATE FUNCTION"))

(defun routine-table-dependencies (transaction routines)
  "Return affected live table descriptors and their bound defaults and checks."
  (let ((oids (mapcar #'pg-routine-oid routines))
        (dependencies nil))
    (when oids
      (catalog-map-visible-relations
       (lambda (name table)
         (declare (ignore name))
         (let ((defaults (loop for column across (pg-class-columns table)
                               when (and (not (pg-column-dropped-p column))
                                         (catalog-expression-uses-routine-p
                                          (pg-column-default-expression column) oids))
                                 collect column))
               (checks (remove-if-not
                        (lambda (check)
                          (catalog-expression-uses-routine-p (getf check :expression) oids))
                        (pg-class-checks table))))
           (when (or defaults checks) (push (list table defaults checks) dependencies))))
       (catalog-transaction-database transaction) :table))
    dependencies))

(defun stage-routine-dependent-expression-drop (transaction dependency)
  "Remove the cooked expressions while preserving the table and missing datums."
  (destructuring-bind (table defaults checks) dependency
    (ensure-current-table table)
    (let* ((replacement (copy-pg-class table))
           (columns (copy-seq (pg-class-columns table))))
      (dolist (column defaults)
        (let ((copy (copy-pg-column column)))
          (setf (pg-column-default-expression copy) nil
                (pg-column-default-sequence-name copy) nil
                (pg-column-default-sql copy) nil
                (aref columns (1- (pg-column-attnum column))) copy)))
      (setf (pg-class-columns replacement) columns
            (pg-class-checks replacement)
            (remove-if (lambda (check) (member check checks)) (pg-class-checks table)))
      (catalog-transaction-stage transaction :table (pg-class-name table) replacement))))

(defun exec-stage-drop-function (stream ast)
  (let* ((transaction (begin-catalog-ddl))
         (routines
           (with-write-catalog-locks
             (collect-sql-routines-to-drop
              transaction ast
              (lambda (name)
                (send-notice stream (format nil "function ~s does not exist, skipping" name)
                             "NOTICE" "42883")))))
         (dependencies (with-write-lock (routine-table-dependencies transaction routines))))
    (when dependencies
      (unless (getf ast :cascade)
        (ereport "2BP01" "stored expressions on table ~s depend on the function"
                 (pg-class-name (caar dependencies))))
      (acquire-transaction-relation-locks
       (mapcar (lambda (dependency) (pg-class-relfilenode (first dependency))) dependencies)))
    (when routines
      (with-write-catalog-locks
        (admit-staged-routine-ddl transaction)
        (dolist (dependency dependencies)
          (stage-routine-dependent-expression-drop transaction dependency))
        (dolist (routine routines)
          (catalog-transaction-stage transaction :routine (pg-routine-signature routine) nil)))))
  (send-command-complete stream "DROP FUNCTION"))
