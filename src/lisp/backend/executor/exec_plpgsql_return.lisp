;;;; Cache statement-local RETURN QUERY calls and deliver set and scalar results.

(in-package #:pg)

(defvar *select-plpgsql-return-query-call* nil
  "Most recent static CALL analyzed within a SELECT slice.")

(defun plpgsql-return-query-call-inputs (query)
  "Recognize positional arguments that read routine parameters or supply NULL outputs."
  (unless (getf query :variadic)
    (loop for syntax in (getf query :arguments)
          for variable = (plpgsql-direct-variable-source syntax)
          when (and variable
                    (plpgsql-variable-argument-slot variable)
                    (member (plpgsql-variable-type variable) '(:int2 :int4 :int8 :text :varchar))
                    (= (plpgsql-variable-typmod variable) -1))
            collect variable into inputs
          else unless (equal syntax (list :const +null+))
                 do (return nil)
          finally (return inputs))))

(defun fixed-plpgsql-return-query-call-modes (routine arguments)
  "Recognize a complete positional CALL with bare NULL only in each OUT slot."
  (when (and routine (pg-routine-result-fields routine)
             (not (pg-routine-variadic-element-type routine)))
    (let ((modes (pg-routine-parameter-modes routine)))
      ;; A default or an OUT operand can equal an input's current value.
      (when (and (= (length modes) (length arguments))
                 (every (lambda (mode syntax)
                          (eq (eq mode :out) (equal syntax (list :const +null+))))
                        modes arguments))
        modes))))

(defun prepare-plpgsql-return-query-call (query)
  "Keep a successful analysis only when every input is an unchanged parameter read."
  (multiple-value-bind (call output-variables routine)
      (let ((*plpgsql-call-destinations* nil))
        (analyze-call-statement (own-plpgsql-syntax query)))
    (declare (ignore output-variables))
    (let ((inputs (plpgsql-return-query-call-inputs query)))
      (if (and inputs
               (fixed-plpgsql-return-query-call-modes routine (getf query :arguments))
               (equal (third call) (mapcar #'plpgsql-variable-expression inputs)))
          (values call
                  (list (list* (first call) (second call)
                               (loop for variable in inputs
                                     for expression in (third call)
                                     collect (list* :parameter (1+ (plpgsql-variable-argument-slot variable))
                                                    (cddddr expression)))
                               (cdddr call))
                        (loop for variable in inputs
                              collect (list (plpgsql-variable-argument-slot variable)
                                            (plpgsql-variable-type variable)
                                            (plpgsql-variable-collation-oid variable)))))
          call))))

(defun plpgsql-analysis-context-matches-p
    (old-database old-routines old-native old-path old-collation
     database routines native path)
  "Return T when the current PL/pgSQL routine analysis context matches a cached snapshot."
  (and (eq database old-database)
       (eq routines old-routines)
       (eq native old-native)
       (equal path old-path)
       (eql *sql-routine-input-collation* old-collation)))

(defmacro with-shared-plpgsql-analysis-context ((database routines native path) &body body)
  "Hold *WRITE-LOCK* and run BODY when a shared PL/pgSQL routine analysis context exists."
  `(with-write-lock
     (multiple-value-bind (,database ,routines ,native ,path)
         (shared-plpgsql-routine-analysis-context)
       (when ,database
         ,@body))))

(defun cached-plpgsql-return-query-call (query)
  "Analyze a static CALL in a SELECT slice and reuse an eligible plan there."
  (when (and *select-plpgsql-return-query-call*
             (null (getf query :bound-call))
             (eq *query-parameter-values* *plpgsql-argument-values*)
             *plpgsql-argument-values*
             (not (or *prepared-routine-bindings* *persistent-expression-context*
                      *validating-sql-routine* *select-analysis-only-p*)))
    (with-shared-plpgsql-analysis-context (database routines native path)
      (when (consp *select-plpgsql-return-query-call*)
        (destructuring-bind (old-query old-database old-routines old-native old-path old-collation
                             plan layout)
            *select-plpgsql-return-query-call*
          (when (and (eq query old-query)
                     (plpgsql-analysis-context-matches-p
                      old-database old-routines old-native old-path old-collation
                      database routines native path)
                     ;; Admission proved that every constant is a bare NULL for an OUT slot.
                     (loop for syntax in (getf query :arguments)
                           always (or (eq (first syntax) :const)
                                      (destructuring-bind (&optional slot type collation) (pop layout)
                                        (let ((variable (plpgsql-direct-variable-source syntax)))
                                          (and variable (eql slot (plpgsql-variable-argument-slot variable))
                                               (eq type (plpgsql-variable-type variable))
                                               (= -1 (plpgsql-variable-typmod variable))
                                               (eql collation (plpgsql-variable-collation-oid variable))))))
                           finally (return (null layout))))
            (return-from cached-plpgsql-return-query-call plan))))
      (multiple-value-bind (call cached) (prepare-plpgsql-return-query-call query)
        (when cached
          (setf *select-plpgsql-return-query-call*
                (list* query database routines native (copy-seq path) *sql-routine-input-collation*
                       cached)))
        call))))

(defun plpgsql-loop-call-literal-p (syntax)
  "Recognize explicit built-in casts of literal integer or text CALL inputs."
  (and (eq (first syntax) :cast)
       (member (third syntax) '(:int2 :int4 :int8 :text :varchar))
       (eql (fourth syntax) -1)
       (null (cddddr syntax))
       (let ((literal (second syntax)))
         (and (eq (first literal) :const) (null (cddr literal))
              (if (member (third syntax) '(:text :varchar))
                  (stringp (second literal))
                  (integerp (second literal)))))))

(defun plpgsql-loop-call-variable (syntax)
  "Recognize a direct read or a widening integer cast of a live local."
  (let* ((cast-p (eq (first syntax) :cast))
         (variable (plpgsql-direct-variable-source (if cast-p (second syntax) syntax))))
    (when (and variable (= (plpgsql-variable-typmod variable) -1)
               (member (plpgsql-variable-type variable) '(:int2 :int4 :int8 :text :varchar))
               (or (not cast-p)
                   (and (eql (fourth syntax) -1) (null (cddddr syntax))
                        (case (plpgsql-variable-type variable)
                          (:int2 (member (third syntax) '(:int4 :int8)))
                          (:int4 (eq (third syntax) :int8))))))
      variable)))

(defun prepare-plpgsql-loop-return-query-call (query)
  "Derive a reusable CALL from the normal analysis of its original arguments."
  (multiple-value-bind (call output-variables routine)
      (let ((*plpgsql-call-destinations* nil))
        (analyze-call-statement (own-plpgsql-syntax query)))
    (declare (ignore output-variables))
    (let ((modes (fixed-plpgsql-return-query-call-modes routine (getf query :arguments)))
          (arguments (third call))
          (variables nil))
      (unless modes (return-from prepare-plpgsql-loop-return-query-call (values call nil)))
      (let ((inputs
              (loop for syntax in (getf query :arguments) for mode in modes
                    unless (eq mode :out)
                      collect
                      (let ((argument (pop arguments))
                            (variable (plpgsql-loop-call-variable syntax)))
                        (cond
                          (variable
                           (let* ((cast-p (eq (first syntax) :cast))
                                  (leaf (if cast-p (second argument) argument)))
                             (unless (and (equal leaf (plpgsql-variable-expression variable))
                                          (or (not cast-p)
                                              (and (eq (first argument) :cast)
                                                   (eq (expr-type argument) (third syntax))
                                                   (= (expr-typmod argument) -1))))
                               (return-from prepare-plpgsql-loop-return-query-call (values call nil)))
                             (push variable variables)
                             (let ((parameter (list* :parameter (length variables) (cddddr leaf))))
                               (if cast-p (list* :cast parameter (cddr argument)) parameter))))
                          ((and (plpgsql-loop-call-literal-p syntax)
                                (eq (first argument) :const)
                                (eq (expr-type argument) (third syntax)))
                           argument)
                          (t (return-from prepare-plpgsql-loop-return-query-call (values call nil))))))))
        (when arguments (return-from prepare-plpgsql-loop-return-query-call (values call nil)))
        (values call (list (list* (first call) (second call) inputs (cdddr call))
                           (coerce (nreverse variables) 'vector)
                           (make-array (length variables))))))))

(defun cached-plpgsql-loop-return-query-call (query)
  "Cache loop CALL analysis under the lexical frame and effective routine catalog."
  (let ((cache (current-plpgsql-loop-expression-cache))
        (arguments (getf query :arguments)))
    (when (and cache *backend* *catalog* *select-plpgsql-return-query-call*
               (null (getf query :bound-call)) (null (getf query :variadic))
               (not (or *prepared-routine-bindings* *persistent-expression-context*
                        *validating-sql-routine* *select-analysis-only-p*))
               ;; Let the existing slice cache handle direct routine-argument reads.
               (some (lambda (syntax)
                       (or (plpgsql-loop-call-literal-p syntax)
                           (let ((variable (plpgsql-loop-call-variable syntax)))
                             (and variable (or (eq (first syntax) :cast)
                                               (null (plpgsql-variable-argument-slot variable)))))))
                     arguments))
      (with-shared-plpgsql-analysis-context (database routines native path)
        (let* ((entry (assoc query (plpgsql-loop-expression-cache-expressions cache) :test #'eq))
               (cached (cdr entry)))
          (destructuring-bind (&optional old-database old-routines old-native old-path collation plan)
              cached
            (when (and plan
                       (plpgsql-analysis-context-matches-p
                        old-database old-routines old-native old-path collation
                        database routines native path))
              (destructuring-bind (call variables input-values) plan
                (map-into input-values #'plpgsql-variable-value variables)
                (return-from cached-plpgsql-loop-return-query-call (values call input-values)))))
          (multiple-value-bind (call plan) (prepare-plpgsql-loop-return-query-call query)
            (when plan
              (let ((snapshot (list database routines native (copy-seq path)
                                    *sql-routine-input-collation* plan)))
                (if entry
                    (setf (cdr entry) snapshot)
                    (push (cons query snapshot) (plpgsql-loop-expression-cache-expressions cache)))))
            call))))))

(defun dynamic-plpgsql-call-parameter-plan-p (query call routine)
  "Check that the analyzed inputs read only their original typed USING slots."
  (let* ((arguments (getf query :arguments))
         (modes (fixed-plpgsql-return-query-call-modes routine arguments))
         (inputs (third call)))
    (when modes
      (loop for syntax in arguments for mode in modes
            always (or (eq mode :out)
                       (and (eq (first syntax) :parameter)
                            (let* ((position (second syntax))
                                   (type (query-parameter-slot position *query-parameter-types*)))
                              (and type (not (eq type :unknown))
                                   (equal (pop inputs) (make-analyzed-query-parameter position type))))))
            finally (return (null inputs))))))

(defun cached-dynamic-plpgsql-return-query-call (query entry)
  "Reuse analysis while the visible catalog and USING types still match."
  (when (and *select-plpgsql-execute-cache*
             (not (or *prepared-routine-bindings* *prepared-coercions*
                      *persistent-expression-context* *validating-sql-routine*
                      *select-analysis-only-p*)))
    (with-shared-plpgsql-analysis-context (database routines native path)
      (let ((plan (plpgsql-execute-cache-entry-return-query-call-plan entry))
            (types *query-parameter-types*))
        (destructuring-bind (&optional old-database old-routines old-native old-path
                               old-types old-collation call)
            plan
          (when (and call
                     (plpgsql-analysis-context-matches-p
                      old-database old-routines old-native old-path old-collation
                      database routines native path)
                     (equalp types old-types))
            (return-from cached-dynamic-plpgsql-return-query-call call)))
        (let* ((original-types (copy-seq types))
               (*plpgsql-call-destinations* nil))
          (multiple-value-bind (call output-variables routine) (analyze-call-statement query)
            (declare (ignore output-variables))
            (when (and (equalp original-types types)
                       (dynamic-plpgsql-call-parameter-plan-p query call routine))
              (setf (plpgsql-execute-cache-entry-return-query-call-plan entry)
                    (list database routines native (copy-seq path) original-types
                          *sql-routine-input-collation* call)))
            call))))))

(defun append-plpgsql-return-query-rows (query &optional static-p dynamic-entry)
  "Append a checked query's rows and return the number appended.
Static syntax is shared with the routine body. Own it when ordinary planning
may specialize the syntax instead of using a loop-local projection."
  (when (getf query :plpgsql-into)
    (ereport "42601" "SELECT INTO query does not return tuples"))
  (recovery-check-statement query)
  (let* ((projection (when static-p (plpgsql-loop-return-query-projection query)))
         (type (getf query :type))
         (query (if (and static-p (not (member type '(:select :call :show))))
                    (own-plpgsql-syntax query)
                    query))
         (routine *plpgsql-routine*)
         (fields (or *plpgsql-expected-record-fields* (pg-routine-result-fields routine)
                     (list (list (pg-routine-name routine) (pg-routine-result-type routine)))))
         (executor (scalar-routine-dml-executor query))
         (count 0))
    (flet ((receive-row (row)
             (append-plpgsql-fixed-row row fields)
             (incf count)
             nil)
           (check-utility-shape (targets)
             (check-plpgsql-return-query-shape
              targets (if (eq (pg-routine-result-type routine) :record)
                          fields
                          (list (cons "" (cdar fields)))))))
      (declare (dynamic-extent #'receive-row))
      (cond
        ((eq type :call)
         (multiple-value-bind (loop-call input-values)
             (when static-p (cached-plpgsql-loop-return-query-call query))
           (let* ((prepared-call
                    (or loop-call
                        (if static-p
                            (cached-plpgsql-return-query-call query)
                            (when dynamic-entry
                              (cached-dynamic-plpgsql-return-query-call query dynamic-entry)))))
                  (statement (if (and static-p (null prepared-call)) (own-plpgsql-syntax query) query)))
             (multiple-value-bind (row targets)
                 (invoke-call-statement statement routine :return-query prepared-call input-values)
               (check-utility-shape targets)
               (receive-row row)))))
        ((eq type :show)
         (let* ((name (getf query :name))
                (all-p (string-equal name "all"))
                ;; SPI resolves a single setting while discovering the result descriptor.
                (value (unless all-p (sql-setting-value name))))
           (check-procedural-utility-volatility routine "SHOW")
           (check-utility-shape
            (if all-p
                (make-list (length (show-result-columns name))
                           :initial-element '(:type :text :typmod -1))
                '((:type :text :typmod -1))))
           (if all-p
               (dolist (row (show-result-rows name))
                 (receive-row (coerce row 'vector)))
               (receive-row (vector value)))))
        ((eq type :explain)
         ;; A read-only routine still analyzes the query before rejecting EXPLAIN.
         (let* ((*select-analysis-only-p*
                  (or *select-analysis-only-p*
                      (and routine (not (eq (pg-routine-volatility routine) :volatile)))))
                (output (render-explain query (lambda ()
                                                (check-procedural-utility-volatility routine "EXPLAIN")))))
           (check-utility-shape (list (list :type (explain-output-type query) :typmod -1)))
           (map-explain-output query output 0 0
                               (lambda (value) (receive-row (vector value))))))
        ((eq type :select)
         (if projection
             (destructuring-bind (targets variables values) projection
               (map-into values #'plpgsql-variable-value variables)
               ;; The receiver borrows projection values only for this call.
               (deliver-direct-plpgsql-return-query-row targets fields #'receive-row values))
             (map-plpgsql-return-query-select query fields #'receive-row static-p)))
        (executor
         (unless (getf query :returning)
           (ereport "42601" "~a query does not return tuples" (symbol-name type)))
         (unless (eq (pg-routine-volatility routine) :volatile)
           (ereport "0A000" "~a is not allowed in a non-volatile function"
                    (symbol-name type)))
         (call-with-routine-dml-returning
          executor query
          :live-receiver
          (lambda (row targets)
            (if row
                (receive-row row)
                (check-plpgsql-return-query-shape targets fields)))))
        (t (ereport "0A000" "RETURN QUERY requires SELECT, CALL, SHOW, EXPLAIN, or DML with RETURNING"))))
    count))

(defun cached-plpgsql-literal-return-show (ast)
  "Return the read-only cached SHOW after a literal EXECUTE has parsed normally."
  (let ((expression (getf ast :expression))
        (cache (or *select-plpgsql-execute-cache* *plpgsql-execute-cache*)))
    (when (and *plpgsql-execute-cache* (consp cache) (null *plpgsql-source*)
               (eq (first expression) :const) (null (cddr expression))
               (stringp (second expression)) (null (getf ast :using)))
      (let* ((entry (find-plpgsql-execute-cache-entry cache (second expression)))
             (statements (and entry (plpgsql-execute-cache-entry-return-query-syntax entry))))
        (when (and (consp statements) (null (rest statements))
                   (eq (getf (first statements) :type) :show))
          (first statements))))))

(defun execute-plpgsql-return-query (ast)
  (record-plpgsql-row-count
   (if (getf ast :expression)
       (call-with-plpgsql-execute-statements
        ast
        (lambda (statements entry)
          (unless statements (ereport "42601" "empty query does not return tuples"))
          (if (and (null (rest statements)) (eq (getf (first statements) :type) :show))
              (append-plpgsql-return-query-rows (first statements) nil entry)
              (loop for statement in statements
                    sum (call-with-plpgsql-statement-snapshot
                         (lambda () (append-plpgsql-return-query-rows statement nil entry)))))))
       (append-plpgsql-return-query-rows (getf ast :query) t))))

(defun normalize-plpgsql-record-result (value fields)
  "Validate a procedural record against the caller's descriptor and detach it."
  (cond
    ((eq value +null+)
     (make-sql-record :fields fields :values (make-array (length fields) :initial-element +null+)))
    ((sql-record-p value)
     (check-plpgsql-return-query-shape
      (mapcar (lambda (field) (list :type (second field) :typmod (third field)))
              (sql-record-fields value))
      fields "returned record type does not match expected record type")
     (make-sql-record :fields fields :values (copy-query-datum (sql-record-values value))))
    (t (ereport "42804" "cannot return non-composite value from function returning composite type"))))

(defun execute-plpgsql-return-next (ast)
  (if *plpgsql-result-variables*
      (append-plpgsql-fixed-row
       (map 'vector #'plpgsql-variable-value *plpgsql-result-variables*)
       (pg-routine-result-fields *plpgsql-routine*))
      (multiple-value-bind (value source) (eval-plpgsql-expression (getf ast :expression))
        (when (and (eq value +null+) (eq source :record))
          (let* ((raw (getf ast :expression))
                 (variable (and (eq (first raw) :column)
                                (find-plpgsql-variable (second raw) (third raw)))))
            (when (and variable (null (plpgsql-variable-row-type-oid variable)))
              (ereport "55000" "record \"~a\" is not assigned yet" (plpgsql-variable-name variable)))))
        (funcall *plpgsql-result-receiver*
                 (if *plpgsql-expected-record-fields*
                     (normalize-plpgsql-record-result value *plpgsql-expected-record-fields*)
                     (copy-query-datum
                      (plpgsql-cast-value value source (pg-routine-result-type *plpgsql-routine*) -1)))))))

(defun execute-plpgsql-return (ast)
  (let ((expression (getf ast :expression)))
    (cond
      (*plpgsql-result-receiver* (throw *plpgsql-return-tag* nil))
      ((and *plpgsql-routine* (pg-routine-procedure-p *plpgsql-routine*))
       (when expression (reject-plpgsql-procedure-return-value *plpgsql-routine*))
       (throw *plpgsql-return-tag* nil))
      ((and *plpgsql-routine* (pg-routine-declared-outputs-p *plpgsql-routine*))
       (when expression (ereport "42804" "RETURN cannot have a parameter in function with OUT parameters"))
       (throw *plpgsql-return-tag* nil))
      (*plpgsql-routine*
       (unless expression (ereport "42601" "RETURN must specify a value"))
       (multiple-value-bind (value source) (eval-plpgsql-expression expression)
         (let ((target (pg-routine-result-type *plpgsql-routine*)))
           (throw *plpgsql-return-tag*
             (if (eq target :record)
                 (if (or (eq value +null+) (sql-record-p value))
                     (copy-query-datum value)
                     (ereport "42804" "cannot return non-composite value from function returning composite type"))
                 (plpgsql-cast-value (copy-query-datum value) source target -1))))))
      (expression (ereport "42804" "RETURN cannot have a parameter in a DO block"))
      (t (throw *plpgsql-return-tag* nil)))))
