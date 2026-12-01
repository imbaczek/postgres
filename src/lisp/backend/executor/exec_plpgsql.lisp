;;;; exec_plpgsql.lisp -- PL/pgSQL statements and routine execution.

(in-package #:pg)

(defvar *plpgsql-routine* nil)

(defvar *plpgsql-found-variable* nil)

(defvar *plpgsql-return-tag* nil)

(defvar *plpgsql-loop-tag* nil)

(defun eval-plpgsql-expression (syntax &optional boolean-p)
  (let* ((expression
           (if (raw-query-sublinks-p syntax)
               (call-with-plpgsql-statement-snapshot
                (lambda ()
                  (multiple-value-bind (row targets)
                      (read-plpgsql-select-row
                       (list :type :select :targets (list (list :expr syntax))) nil)
                    (let ((target (first targets)))
                      (list :const (aref row 0) :explicit-cast t
                            :type (getf target :type) :typmod (getf target :typmod))))))
               (analyze-expr syntax nil)))
         (typed (if boolean-p (coerce-boolean-expression expression "PL/pgSQL condition") expression)))
    (values (eval-expr typed #()) (expr-type typed))))

(defun plpgsql-cast-value (value source target typmod)
  (cond ((eq value +null+) +null+)
        ((sql-assignment-coercion-p source target) (sql-cast-value value source target typmod))
        (t (sql-cast-value (value->text value source) :text target typmod))))

(defun plpgsql-target-variable (name)
  (let ((variable (find name *plpgsql-variables* :key #'plpgsql-variable-name :test #'equal)))
    (unless variable (ereport "42601" "\"~a\" is not a known variable" name))
    (when (plpgsql-variable-constant-p variable)
      (ereport "22005" "variable \"~a\" is declared CONSTANT" name))
    variable))

(defun assign-plpgsql-variable (variable value source)
  (let ((coerced (plpgsql-cast-value (copy-subquery-value value) source
                                     (plpgsql-variable-type variable)
                                     (plpgsql-variable-typmod variable)))
        (slot (plpgsql-variable-argument-slot variable)))
    (setf (plpgsql-variable-value variable) coerced)
    (when slot (setf (svref *query-parameter-values* slot) coerced))))

(defun initialize-plpgsql-block-variables (declarations)
  (let ((names nil))
    (dolist (declaration declarations)
      (destructuring-bind (name type typmod default) declaration
        (when (member name names :test #'equal)
          (ereport "42601" "duplicate declaration of variable \"~a\"" name))
        (push name names)
        (let ((variable (make-plpgsql-variable :name name :type type :typmod typmod :value +null+)))
          (when default
            (multiple-value-bind (value source) (eval-plpgsql-expression default)
              (assign-plpgsql-variable variable value source)))
          (push variable *plpgsql-variables*))))))

(defun plpgsql-raise-message (ast)
  (cond
    ((getf ast :format)
     (let ((format-text (getf ast :format))
           (arguments (copy-list (getf ast :arguments))))
       (with-output-to-string (output)
         (loop for index from 0 below (length format-text)
               for character = (char format-text index)
               do (cond
                    ((char/= character #\%) (write-char character output))
                    ((and (< (1+ index) (length format-text))
                          (char= #\% (char format-text (1+ index))))
                     (incf index)
                     (write-char #\% output))
                    (arguments
                     (multiple-value-bind (value type) (eval-plpgsql-expression (pop arguments))
                       (write-string (if (eq value +null+) "<NULL>" (value->text value type)) output)))
                    (t (ereport "42601" "too few parameters specified for RAISE"))))
         (when arguments (ereport "42601" "too many parameters specified for RAISE")))))
    ((getf ast :message)
     (multiple-value-bind (value type) (eval-plpgsql-expression (getf ast :message))
       (when (eq value +null+) (ereport "22004" "RAISE statement option cannot be null"))
       (value->text value type)))
    (t (or (getf ast :condition-name) (getf ast :state)))))

(defun read-plpgsql-select-row (query strict-p &key drain-p found-variable)
  "Copy the first result and check cardinality; dynamic EXECUTE drains all rows."
  (let* ((plan (plan-select-query query))
         (targets (getf (query-plan-prepared plan) :targets))
         (row nil)
         (additional-row-p nil))
    (call-with-admitted-select-plan
     plan (lambda (relations)
            (map-query-plan-rows
             plan relations
             (lambda (result)
               (cond (row
                      (setf additional-row-p t)
                      (unless drain-p :stop))
                     (t
                      (setf row (copy-subquery-value (car result)))
                      (unless (or strict-p drain-p) :stop)))))))
    (when found-variable
      (setf (plpgsql-variable-value found-variable) (not (null row))))
    (when strict-p
      (cond ((null row) (ereport "P0002" "query returned no rows"))
            (additional-row-p (ereport "P0003" "query returned more than one row"))))
    (values row targets)))

(defun assign-plpgsql-select-row (variables row targets)
  (loop for variable in variables for column from 0
        for target = (nth column targets)
        for value = (if (and row target) (aref row column) +null+)
        do (assign-plpgsql-variable variable value (getf target :type))))

(defun execute-plpgsql-select-into (ast)
  (let ((variables (mapcar #'plpgsql-target-variable (getf ast :names))))
    (multiple-value-bind (row targets)
        (read-plpgsql-select-row (getf ast :query) (getf ast :strict)
                                 :found-variable *plpgsql-found-variable*)
      (assign-plpgsql-select-row variables row targets))))

(defun evaluate-plpgsql-execute-parameters (syntax)
  "Evaluate USING expressions once before switching to the dynamic SQL scope."
  (let ((types (make-array (length syntax)))
        (values (make-array (length syntax))))
    (loop for expression in syntax for slot from 0
          do (multiple-value-bind (value type) (eval-plpgsql-expression expression)
               (setf (svref values slot) value
                     (svref types slot) type)))
    (values types values)))

(defun execute-plpgsql-dynamic-sql (ast)
  (multiple-value-bind (value type) (eval-plpgsql-expression (getf ast :expression))
    (when (eq value +null+) (ereport "22004" "query string argument of EXECUTE is null"))
    (let ((query (value->text value type))
          (variables (mapcar #'plpgsql-target-variable (getf ast :names))))
      (multiple-value-bind (types values) (evaluate-plpgsql-execute-parameters (getf ast :using))
        (let* ((statements (parse-statements query))
               (statement (first statements)))
          (unless (and statement (null (rest statements)))
            (ereport "0A000" "EXECUTE requires exactly one SQL statement"))
          (multiple-value-bind (row targets)
              (let ((*query-parameter-types* types)
                    (*query-parameter-values* values)
                    (*sql-routine-parse-context* nil)
                    (*plpgsql-execution-p* nil)
                    (executor (scalar-routine-dml-executor statement)))
                (recovery-check-statement statement)
                (cond
                  ((eq (getf statement :type) :select)
                   (if variables
                       (read-plpgsql-select-row statement (getf ast :strict) :drain-p t)
                       (progn (exec-perform statement) (values nil nil))))
                  ((and (not variables) executor)
                   (when (and *plpgsql-routine*
                              (not (eq (pg-routine-volatility *plpgsql-routine*) :volatile)))
                     (ereport "0A000" "write commands are not allowed in a non-volatile function"))
                   (execute-scalar-routine-dml executor statement nil)
                   (values nil nil))
                  (t (ereport "0A000" "unsupported statement for PL/pgSQL EXECUTE"))))
            (when variables (assign-plpgsql-select-row variables row targets))))))))

(defun call-with-fresh-routine-snapshot (function)
  "Advance the command ID, run FUNCTION and restore the caller's snapshot."
  (declare (dynamic-extent function))
  (let ((saved-snapshot (backend-snapshot *backend*))
        (*statement-snapshot-override* nil))
    (unwind-protect
         (with-statement-snapshot
             (snapshot (lambda (registration) (statement-start registration t)))
           (funcall function))
      (setf (backend-snapshot *backend*) saved-snapshot))))

(defun call-with-plpgsql-statement-snapshot (function)
  (declare (dynamic-extent function))
  (let ((*subquery-execution-active-p* nil))
    (if *plpgsql-routine*
        (call-with-sql-routine-statement *plpgsql-routine* function)
        (call-with-fresh-routine-snapshot function))))

(defun execute-plpgsql-return (ast)
  (let ((expression (getf ast :expression)))
    (cond
      (*plpgsql-routine*
       (unless expression (ereport "42601" "RETURN must specify a value"))
       (multiple-value-bind (value source) (eval-plpgsql-expression expression)
         (throw *plpgsql-return-tag*
           (plpgsql-cast-value (copy-subquery-value value) source
                               (pg-routine-result-type *plpgsql-routine*) -1))))
      (expression (ereport "42804" "RETURN cannot have a parameter in a DO block"))
      (t (throw *plpgsql-return-tag* nil)))))

(defvar *plpgsql-exception* nil)

(defvar *plpgsql-subtransaction-depth* 0)

(defun call-with-plpgsql-subtransaction (function)
  "Run a block under the heap and resource checkpoints used by SAVEPOINT."
  (declare (dynamic-extent function))
  (let* ((backend *backend*)
         (outer (backend-savepoints backend))
         (checkpoint (capture-backend-savepoint backend nil))
         (*plpgsql-subtransaction-depth* (1+ *plpgsql-subtransaction-depth*)))
    (unwind-protect
         (progn
           (push checkpoint (backend-savepoints backend))
           (handler-case (progn (funcall function) nil)
             (error (condition)
               (when (or (fatal-error-p condition)
                         (not (member checkpoint (backend-savepoints backend))))
                 (error condition))
               (rollback-backend-savepoint backend checkpoint)
               condition)))
      (sb-sys:without-interrupts
        (when (member checkpoint (backend-savepoints backend))
          (setf (backend-savepoints backend) outer)
          (unless outer (setf (backend-heap-undo-log backend) nil)))))))

(defun plpgsql-exception-matches-p (state condition)
  (if (eq condition :others)
      (not (member state '("57014" "P0004") :test #'equal))
      (or (string= state condition)
          (and (string= condition "000" :start1 2)
               (string= state condition :end1 2 :end2 2)))))

(defun execute-plpgsql-exception-handler (stream condition handlers)
  (unless (typep condition 'pg-error) (error condition))
  (let* ((state (pg-error-sqlstate condition))
         (handler (find-if (lambda (entry)
                             (some (lambda (name) (plpgsql-exception-matches-p state name))
                                   (first entry)))
                           handlers)))
    (unless handler (error condition))
    (let ((*plpgsql-exception* condition)
          (*plpgsql-variables*
            (list* (make-plpgsql-variable :name "sqlstate" :type :text :typmod -1
                                          :value state :constant-p t)
                   (make-plpgsql-variable :name "sqlerrm" :type :text :typmod -1
                                          :value (pg-error-message condition) :constant-p t)
                   *plpgsql-variables*)))
      (dolist (statement (second handler))
        (execute-do-statement stream statement)))))

(defun execute-plpgsql-block-body (stream ast)
  (let ((handlers (getf ast :handlers))
        (statements (getf ast :statements)))
    (flet ((body ()
             (dolist (statement statements)
               (execute-do-statement stream statement))))
      (if handlers
          (let ((condition (call-with-plpgsql-subtransaction #'body)))
            (when condition (execute-plpgsql-exception-handler stream condition handlers)))
          (body)))))

(defun execute-plpgsql-stacked-diagnostics (assignments)
  (let ((condition *plpgsql-exception*))
    (unless condition
      (ereport "0Z002" "GET STACKED DIAGNOSTICS cannot be used outside an exception handler"))
    (dolist (assignment assignments)
      (destructuring-bind (name item) assignment
        (let ((value (cond ((string= item "returned_sqlstate") (pg-error-sqlstate condition))
                           ((string= item "message_text") (pg-error-message condition))
                           ((string= item "pg_exception_detail") (pg-error-detail condition))
                           ((string= item "pg_exception_hint") (pg-error-hint condition))
                           (t (ereport "0A000" "unsupported stacked diagnostics item ~a" item)))))
          (assign-plpgsql-variable (plpgsql-target-variable name) (or value "") :text))))))

(defun execute-do-statement (stream ast)
  "Execute a PL/pgSQL statement in the surrounding transaction."
  (check-for-interrupts)
  (case (getf ast :type)
    (:do-null (values))
    (:do-block
        (let ((*plpgsql-variables* *plpgsql-variables*))
          (initialize-plpgsql-block-variables (getf ast :declarations))
          (execute-plpgsql-block-body stream ast)))
    (:do-if
        (dolist (statement (getf ast (if (true-p (eval-plpgsql-expression (getf ast :condition) t))
                                         :then :else)))
          (execute-do-statement stream statement)))
    (:do-loop
        (let ((*plpgsql-loop-tag* (gensym "PLPGSQL-LOOP-"))
              (condition (getf ast :condition)))
          (catch *plpgsql-loop-tag*
            (loop while (or (null condition) (true-p (eval-plpgsql-expression condition t)))
                  do (check-for-interrupts)
                     (dolist (statement (getf ast :statements))
                       (execute-do-statement stream statement))))))
    (:do-exit
        (unless *plpgsql-loop-tag* (ereport "42601" "EXIT cannot be used outside a loop"))
      (when (or (null (getf ast :condition))
                (true-p (eval-plpgsql-expression (getf ast :condition) t)))
        (throw *plpgsql-loop-tag* nil)))
    (:do-assign
        (let ((variable (plpgsql-target-variable (getf ast :name))))
          (multiple-value-bind (value type) (eval-plpgsql-expression (getf ast :expression))
            (assign-plpgsql-variable variable value type))))
    (:do-return (execute-plpgsql-return ast))
    (:do-raise (ereport (getf ast :state) "~a" (plpgsql-raise-message ast)))
    (:do-reraise
        (if *plpgsql-exception*
            (error *plpgsql-exception*)
            (ereport "0Z002" "RAISE without parameters cannot be used outside an exception handler")))
    (:do-stacked-diagnostics (execute-plpgsql-stacked-diagnostics (getf ast :assignments)))
    (otherwise
     (call-with-plpgsql-statement-snapshot
      (lambda ()
        (unless (eq (getf ast :type) :do-execute)
          (recovery-check-statement (or (getf ast :query) ast)))
        (case (getf ast :type)
          (:perform
           (setf (plpgsql-variable-value *plpgsql-found-variable*) (exec-perform (getf ast :query))))
          (:do-select-into (execute-plpgsql-select-into ast))
          (:do-execute (execute-plpgsql-dynamic-sql ast))
          (otherwise
           (when (or *plpgsql-routine* (plusp *plpgsql-subtransaction-depth*))
             (ereport "0A000" "utility commands are not supported in this PL/pgSQL context"))
           (case (getf ast :type)
             ((:create-role :alter-role :grant-role-function) (exec-role-change stream ast))
             (:set (exec-set stream ast))
             (:reset (exec-reset stream ast))
             (t (ereport "0A000" "unsupported PL/pgSQL statement"))))))))))

(defun validate-plpgsql-block (block routine)
  "Resolve procedural targets without evaluating expressions or executing SQL."
  (labels ((require-target (name scope)
             (let ((binding (assoc name scope :test #'equal)))
               (unless binding (ereport "42601" "\"~a\" is not a known variable" name))
               (when (cdr binding)
                 (ereport "22005" "variable \"~a\" is declared CONSTANT" name))))
           (visit-list (statements scope in-loop-p)
             (dolist (statement statements) (visit statement scope in-loop-p)))
           (visit (ast scope in-loop-p)
             (case (getf ast :type)
               (:do-block
                   (let ((locals nil))
                     (dolist (declaration (getf ast :declarations))
                       (let ((name (first declaration)))
                         (when (assoc name locals :test #'equal)
                           (ereport "42601" "duplicate declaration of variable \"~a\"" name))
                         (push (cons name nil) locals)))
                     (let ((nested (append locals scope)))
                       (visit-list (getf ast :statements) nested in-loop-p)
                       (dolist (handler (getf ast :handlers))
                         (visit-list (second handler)
                                     (list* '("sqlstate" . t) '("sqlerrm" . t) nested)
                                     in-loop-p)))))
               (:do-if
                   (visit-list (getf ast :then) scope in-loop-p)
                 (visit-list (getf ast :else) scope in-loop-p))
               (:do-loop (visit-list (getf ast :statements) scope t))
               (:do-exit
                   (unless in-loop-p (ereport "42601" "EXIT cannot be used outside a loop")))
               (:do-assign (require-target (getf ast :name) scope))
               ((:do-select-into :do-execute)
                (dolist (name (getf ast :names)) (require-target name scope)))
               (:do-stacked-diagnostics
                   (dolist (assignment (getf ast :assignments))
                     (require-target (first assignment) scope)))
               (:do-return
                   (cond ((and routine (null (getf ast :expression)))
                          (ereport "42601" "RETURN must specify a value"))
                         ((and (null routine) (getf ast :expression))
                          (ereport "42804" "RETURN cannot have a parameter in a DO block")))))))
    (visit block
           (cons '("found") (when routine
                              (loop for name in (pg-routine-argument-names routine)
                                    when name collect (cons name nil))))
           nil))
  block)

(defun run-plpgsql-block (stream block &optional routine arguments)
  "Share the procedural frame between anonymous blocks and scalar routines."
  (validate-plpgsql-block block routine)
  (let* ((*plpgsql-routine* routine)
         (*plpgsql-execution-p* t)
         (*statement-nested-p* t)
         (*plpgsql-found-variable*
           (make-plpgsql-variable :name "found" :type :bool :typmod -1 :value nil))
         (*plpgsql-exception* nil)
         (*plpgsql-loop-tag* nil)
         (*plpgsql-return-tag* (gensym "PLPGSQL-RETURN-"))
         (*sql-routine-parse-context* routine)
         (*query-parameter-types* (when routine (coerce (pg-routine-argument-types routine) 'vector)))
         (*query-parameter-values* (when routine (coerce arguments 'vector)))
         (*plpgsql-variables*
           (cons *plpgsql-found-variable*
                 (when routine
                   (loop for name in (pg-routine-argument-names routine)
                         for type in (pg-routine-argument-types routine)
                         for slot from 0
                         when name collect (make-plpgsql-variable :name name :type type :typmod -1
                                                                  :argument-slot slot
                                                                  :value (svref *query-parameter-values* slot)))))))

    (catch *plpgsql-return-tag*
      (execute-do-statement stream block)
      (when routine (ereport "2F005" "control reached end of function without RETURN")))))

(defun exec-do (stream ast)
  "Execute an anonymous block and publish only the enclosing DO completion."
  (let ((block (do-statement-block ast))
        (*executing-do-p* t)
        (*defer-command-complete-p* t)
        (*deferred-command-completes* nil))
    (session-remember-settings)
    (run-plpgsql-block stream block))
  (send-command-complete stream "DO"))
