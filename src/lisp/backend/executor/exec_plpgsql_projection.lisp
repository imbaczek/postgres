;;;; Prepare and deliver direct RETURN QUERY projections.

(in-package #:pg)

(defun check-plpgsql-return-query-shape (targets fields &optional (message "structure of query does not match function result type"))
  "Check the query's descriptor before any rows are appended."
  (loop for target in targets
        for (name expected expected-typmod) in fields
        for position from 1
        for actual = (getf target :type)
        for actual-typmod = (or (getf target :typmod) -1)
        unless (and (eq actual expected)
                    (or (null expected-typmod) (minusp expected-typmod)
                        (= actual-typmod expected-typmod)))
          do (ereport "42804" "~a" message
                      :detail (format nil "Returned type ~a does not match expected type ~a in column ~s (position ~d)."
                                      (sql-format-type-name actual actual-typmod)
                                      (sql-format-type-name expected (or expected-typmod -1))
                                      name position)))
  (unless (= (length targets) (length fields))
    (ereport "42804" "~a" message
             :detail (format nil "Number of returned columns (~d) does not match expected column count (~d)."
                             (length targets) (length fields)))))

(defun append-plpgsql-fixed-row (row fields)
  "Deliver a checked row to the receiver, detaching any payload it may retain."
  (cond (*plpgsql-result-receiver-borrows-rows-p*
         (funcall *plpgsql-result-receiver* row t))
        ((eq (pg-routine-result-type *plpgsql-routine*) :record)
         (funcall *plpgsql-result-receiver*
                  (make-sql-record :fields fields :values (copy-query-datum row))))
        (t (funcall *plpgsql-result-receiver* (copy-query-datum (aref row 0))))))

(defun plain-plpgsql-return-query-targets (query)
  "Return the raw targets of a SELECT with no sources or result modifiers."
  (when (and (eq (getf query :type) :select)
             (loop for (key value) on query by #'cddr
                   always (or (null value) (member key '(:type :targets)))))
    (getf query :targets)))

(defun native-plpgsql-setting-call-p (expression)
  "Recognize the analyzed native setting call after routine resolution."
  (and (eq (first expression) :func)
       (string= (second expression) "current_setting")
       (getf (cdddr expression) :builtin-argument-types)
       (not (getf (cdddr expression) :bootstrap-routine-oid))))

(defun plpgsql-setting-literal-call-p (expression)
  "Recognize the setting calls that can be analyzed outside a query frame."
  (and (eq (first expression) :func)
       (string= (second expression) "current_setting")
       (or (null (cdddr expression))
           (equal (cdddr expression) '(:schema "pg_catalog")))
       (destructuring-bind (&optional setting missing-ok &rest others) (third expression)
         (and (null others)
              (eq (first setting) :const)
              (stringp (second setting))
              (null (cddr setting))
              (or (null missing-ok)
                  (and (eq (first missing-ok) :bool)
                       (null (cddr missing-ok))))))))

(defun plpgsql-return-query-setting-targets-locked (raw-targets &optional static-p)
  "Analyze RAW-TARGETS under the catalog writer lock, keeping only native setting calls."
  (when static-p
    (setf raw-targets (own-plpgsql-syntax raw-targets)))
  (let ((*select-aggregate-analysis* nil)
        (*select-analysis-frame* nil)
        (scope (make-select-scope)))
    (handler-case
        (loop for raw-target in raw-targets
              for target = (analyze-target raw-target scope)
              unless (native-plpgsql-setting-call-p (getf target :expr)) do (return nil)
                collect target)
      (pg-error (condition)
        ;; The normal SELECT analyzer supplies query-context diagnostics.
        (when (or (fatal-error-p condition)
                  (string= (pg-error-sqlstate condition) "57014"))
          (error condition))
        nil))))

(defun shared-plpgsql-routine-analysis-context ()
  "Under the writer lock, identify the catalog view for reusable routine analysis.
Private catalog changes and pending portal refreshes require ordinary analysis."
  (unless (or (backend-catalog-transaction *backend*)
              (and *use-portal-routine-catalog*
                   (backend-portal-routine-accept-pending-p *backend*)))
    (let ((database (current-database)))
      (values database
              (or (and *use-portal-routine-catalog*
                       (backend-portal-routine-catalog *backend*))
                  (database-routines database))
              (database-native-routine-namespaces database)
              (session-search-path)))))

(defun cached-plpgsql-return-query-setting-targets (query raw-targets)
  "Reuse analysis while the effective routine catalogs and search path still match.
Call under the writer lock so a newly resolved target and its catalog view
agree. Private catalog edits and pending portal acceptance require fresh analysis."
  (multiple-value-bind (database routines native-overrides path)
      (shared-plpgsql-routine-analysis-context)
    (unless database
      (return-from cached-plpgsql-return-query-setting-targets
        (plpgsql-return-query-setting-targets-locked raw-targets t)))
    (let ((entry (assoc query (plpgsql-loop-expression-cache-settings *plpgsql-loop-expressions*)
                        :test #'eq)))
      (destructuring-bind (&optional targets old-database old-routines old-native-overrides old-path)
          (cdr entry)
        (when (and targets
                   (eq database old-database)
                   (eq routines old-routines)
                   (eq native-overrides old-native-overrides)
                   (equal path old-path))
          (return-from cached-plpgsql-return-query-setting-targets targets)))
      (let ((targets (plpgsql-return-query-setting-targets-locked raw-targets t)))
        (cond (targets
               (let ((value (list targets database routines native-overrides (copy-seq path))))
                 (if entry
                     (setf (cdr entry) value)
                     (push (cons query value) (plpgsql-loop-expression-cache-settings *plpgsql-loop-expressions*)))))
              (entry (setf (cdr entry) nil)))
        targets))))

(defun prepare-plpgsql-return-query-setting-targets (query &optional static-p)
  "Analyze literal setting calls without building full SELECT state.
Cache native resolution for eligible static loops. The row evaluator reads
the current setting after the lock is released."
  (when (and (not *query-plan-instrumentation-p*)
             (not *datum-origin-capture*)
             (not *prepared-routine-bindings*)
             (not *select-outer-scope*)
             (not *cte-definition-analysis-p*))
    (let ((raw-targets (plain-plpgsql-return-query-targets query)))
      (when (and raw-targets
                 (every (lambda (target) (plpgsql-setting-literal-call-p (getf target :expr)))
                        raw-targets))
        (with-write-lock
          (if (and static-p (current-plpgsql-loop-expression-cache)
                   *backend* *catalog*
                   (not *validating-sql-routine*)
                   (not *persistent-expression-context*)
                   (not *view-routine-bindings*))
              (cached-plpgsql-return-query-setting-targets query raw-targets)
              (plpgsql-return-query-setting-targets-locked raw-targets static-p)))))))

(defun direct-plpgsql-return-query-targets (prepared &optional allow-bytea-literal-p)
  "Recognize a freshly analyzed SELECT that evaluates one scalar row directly.
The physical tree must be a projection of Result. The ordinary planner handles
source dependencies, instrumentation, and expressions that may execute a plan.
A native setting lookup reads live session state without opening a query."
  (when (and (not *query-plan-instrumentation-p*)
             (not *datum-origin-capture*)
             (notany (lambda (key) (getf prepared key))
                     '(:relations :ctes :sublinks :set-operation :where :has-having :deferred-window-folding)))
    (let ((targets (getf prepared :targets)))
      (when (and targets
                 (every (lambda (target)
                          (let ((expr (getf target :expr)))
                            (or (simple-scalar-expression-p expr t)
                                (and allow-bytea-literal-p (eq (first expr) :const)
                                     (eq (expr-type expr) :bytea))
                                (and (native-plpgsql-setting-call-p expr)
                                     (every (lambda (argument)
                                              (simple-scalar-expression-p argument t))
                                            (third expr))))))
                        targets))
        (let ((node (build-select-plan-tree prepared t nil)))
          (when (and (eq (first node) :project)
                     (equal (third node) '(:result))
                     (not (cdddr node)))
            targets))))))

(defun unwrap-plpgsql-loop-scalar-selects (expression)
  "Peel plain scalar SELECTs at the target boundary for projection analysis.
The parameterizer admits only expressions that produce one value. A scalar
subquery used as an operand keeps its own type resolution in ordinary planning."
  (loop while (and (consp expression)
                   (eq (first expression) :sublink)
                   (eq (second expression) :scalar)
                   (equal (cdddr expression) '(nil nil)))
        for targets = (plain-plpgsql-return-query-targets (third expression))
        while (and targets (not (rest targets)))
        do (setf expression (getf (first targets) :expr)))
  expression)

(defun prepare-plpgsql-loop-return-query (query)
  "Prepare a source-free projection whose local variables can be rebound each iteration.
Local integers, literals, and these built-in casts need no catalog or session
invalidation. Ordinary analysis still verifies that the resolved SELECT is a
direct projection."
  (let ((source-targets (plain-plpgsql-return-query-targets query))
        (variables nil))
    (when source-targets
      (labels ((parameterize (expression)
                 (case (first expression)
                   (:column
                    (let ((variable (plpgsql-direct-variable-source expression)))
                      (when (and variable
                                 (member (plpgsql-variable-type variable) '(:int2 :int4 :int8))
                                 (= (plpgsql-variable-typmod variable) -1))
                        (push variable variables)
                        (list :parameter (length variables)))))
                   (:cast
                    (when (and (member (third expression) '(:int2 :int4 :int8 :text :varchar :bytea))
                               (null (cddddr expression)))
                      (let ((operand (parameterize (second expression))))
                        (when operand
                          (list :cast operand (third expression) (fourth expression))))))
                   (:const
                    (when (and (null (cddr expression))
                               (or (integerp (second expression)) (stringp (second expression))))
                      (own-plpgsql-syntax expression))))))
        (let* ((raw-targets
                 (loop for target in source-targets
                       for syntax = (unwrap-plpgsql-loop-scalar-selects (getf target :expr))
                       for expression = (parameterize syntax)
                       unless expression do (return-from prepare-plpgsql-loop-return-query nil)
                         collect (list :expr expression :alias (getf target :alias))))
               (variables (coerce (nreverse variables) 'vector))
               (*query-parameter-types* (map 'vector #'plpgsql-variable-type variables))
               (targets (direct-plpgsql-return-query-targets
                         (prepare-select (list :type :select :targets raw-targets)) t)))
          (when targets
            (list targets variables (make-array (length variables)))))))))

(defun plpgsql-loop-return-query-projection (query)
  "Reuse the projection within its lexical frame, including a failed admission."
  (when (and (eq (getf query :type) :select)
             (current-plpgsql-loop-expression-cache)
             (not *query-plan-instrumentation-p*)
             (not *datum-origin-capture*))
    (let ((entry (assoc query (plpgsql-loop-expression-cache-expressions *plpgsql-loop-expressions*)
                        :test #'eq)))
      (if entry
          (cdr entry)
          (let ((projection (prepare-plpgsql-loop-return-query query)))
            (push (cons query projection)
                  (plpgsql-loop-expression-cache-expressions *plpgsql-loop-expressions*))
            projection)))))

(defun deliver-direct-plpgsql-return-query-row (targets fields receive-row &optional (parameter-values *query-parameter-values*) evaluate-target)
  "Check the descriptor before evaluating a source-free projection."
  (declare (dynamic-extent receive-row))
  (check-plpgsql-return-query-shape targets fields)
  (check-for-interrupts)
  (let ((row (let ((*query-parameter-values* parameter-values))
               (if evaluate-target
                   (map 'vector evaluate-target targets)
                   (car (make-select-result-row #() nil targets))))))
    (if (eq (funcall receive-row row) :stop)
        :stop
        (check-for-interrupts))))

(defun eval-plpgsql-return-query-setting-target (target)
  "Evaluate a resolved native setting target against the live session."
  (let* ((expression (getf target :expr))
         (arguments (third expression))
         (name (first arguments))
         (missing-ok (second arguments)))
    (if (and (eq (first name) :const) (stringp (second name))
             (or (null missing-ok) (eq (first missing-ok) :bool)))
        (sql-setting-value (second name) (second missing-ok))
        (eval-expr expression #()))))

(defun map-plpgsql-return-query-select (query fields receive-row &optional static-p)
  "Check the SELECT descriptor before delivering any of its rows."
  (declare (dynamic-extent receive-row))
  (let ((settings (prepare-plpgsql-return-query-setting-targets query static-p)))
    (when settings
      (return-from map-plpgsql-return-query-select
        (deliver-direct-plpgsql-return-query-row settings fields receive-row
                                                 *query-parameter-values*
                                                 #'eval-plpgsql-return-query-setting-target))))
  (with-admitted-routine-select (plan targets relations)
      (let* ((prepared (prepare-select (if static-p (own-plpgsql-syntax query) query)))
             (direct-targets (direct-plpgsql-return-query-targets prepared)))
        (when direct-targets
          (return-from map-plpgsql-return-query-select
            (deliver-direct-plpgsql-return-query-row direct-targets fields receive-row)))
        (plan-prepared-select prepared))
    (check-plpgsql-return-query-shape targets fields)
    (let* ((root (query-plan-physical plan))
           (*select-wire-text-demand*
             ;; A sort may write its own spill before the routine receiver.
             (when (and *plpgsql-result-wire-text-slots* (eq (first root) :project))
               (simple-select-wire-text-demand root relations *plpgsql-result-wire-text-slots*))))
      (map-query-plan-rows plan relations receive-row :borrow-row-values-p t))))
