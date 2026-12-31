;;;; Cached syntax, scalar SQL inlining and expression binding for visible routine descriptors.

(in-package #:pg)

;; Query analysis can enter routine planning, which analyzes the body in
;; its own scope. These are the recursive entry points for that analysis.
(declaim (ftype (function (t &optional t) *) prepare-select-internal)
         (ftype (function (t) *) plan-select-query)
         (ftype (function (t t) *) validate-plpgsql-block))

(defun parse-scalar-sql-routine-statements (source &optional procedure-p)
  "Check admitted SQL body statements and the final result required by functions."
  (let ((statements (parse-statements source)))
    (unless (or procedure-p statements)
      (ereport "42P13" "empty function body"))
    (dolist (statement statements)
      (unless (member (getf statement :type) '(:select :insert :update :delete :merge :call))
        (ereport "0A000" "statement type ~a is not supported in a SQL function"
                 (getf statement :type))))
    (unless procedure-p
      (let ((last (car (last statements))))
        (unless (or (eq (getf last :type) :select) (getf last :returning))
          (ereport "42P13" "function's final statement must be SELECT or have RETURNING"))))
    statements))

(defparameter *parsed-routine-bodies* (make-hash-table :test #'eq :weakness :key)
  "Raw routine syntax by visible descriptor. Reset on executor code reload.")

(defvar *parsed-routine-body-lock*
  (sb-thread:make-mutex :name "pg routine body cache"))

(defun copy-stored-routine-syntax (syntax)
  "Detach raw parse nodes, including relation structs the datum copier shares."
  (typecase syntax
    ((or symbol number character) syntax)
    (string (copy-seq syntax))
    (sql-derived-relation
     (make-sql-derived-relation :query (copy-stored-routine-syntax (sql-derived-relation-query syntax))))
    (sql-relation-name
     (make-sql-relation-name :schema (copy-stored-routine-syntax (sql-relation-name-schema syntax))
                             :name (copy-stored-routine-syntax (sql-relation-name-name syntax))))
    (cons
     (let* ((head (cons nil nil))
            (tail head))
       (loop for node = syntax then (cdr node)
             do (setf (car tail) (copy-stored-routine-syntax (car node)))
             while (consp (cdr node))
             do (setf (cdr tail) (cons nil nil)
                      tail (cdr tail))
             finally (setf (cdr tail) (copy-stored-routine-syntax (cdr node))))
       head))
    (simple-vector (map 'vector #'copy-stored-routine-syntax syntax))
    (t (copy-query-datum syntax))))

(defun cached-stored-routine-body (routine)
  "Return the shared, read-only syntax for the visible descriptor.
Keep observed parsing separate because it retains nested statement text."
  (let ((mode (if *statement-statistics-store* 1 0)))
    (sb-thread:with-mutex (*parsed-routine-body-lock*)
      (let* ((entries (gethash routine *parsed-routine-bodies*))
             (cached (and entries (svref entries mode))))
        (or cached
            (let ((parsed (ecase (pg-routine-language routine)
                            (:sql
                             (let ((body (pg-routine-sql-body routine)))
                               (if body
                                   (loop for statement in (second (pg-sql-routine-body-syntax body))
                                         collect (if (eq (getf statement :type) :return)
                                                     (getf statement :query)
                                                     statement))
                                   (parse-scalar-sql-routine-statements (pg-routine-source routine) (pg-routine-procedure-p routine)))))
                            (:plpgsql (validate-plpgsql-block
                                       (compile-do-source (pg-routine-source routine)) routine)))))
              (unless entries
                (setf entries (make-array 2 :initial-element nil)
                      (gethash routine *parsed-routine-bodies*) entries))
              (setf (svref entries mode) parsed)))))))

(defvar *select-plpgsql-body-cache* nil
  "Last validated PL/pgSQL body in the current SELECT slice, or NIL outside a slice.")

(defun select-plpgsql-routine-body (routine)
  "Reuse read-only syntax without locking on each call.
Descriptor and table identity invalidate a hit after replacement or reload.
Observed bodies retain nested statement text."
  (let ((entry *select-plpgsql-body-cache*)
        (table *parsed-routine-bodies*)
        (observed-p (not (null *statement-statistics-store*))))
    (if (and (consp entry) (eq routine (first entry))
             (eq table (second entry)) (eq observed-p (third entry)))
        (cdddr entry)
        (let ((body (cached-stored-routine-body routine)))
          (when entry
            (setf *select-plpgsql-body-cache* (list* routine table observed-p body)))
          body))))

(defun parsed-stored-routine-body (routine)
  "Return an owned copy of cached routine syntax for SQL execution and callers."
  (copy-stored-routine-syntax (cached-stored-routine-body routine)))

(defvar *sql-routine-call-depth* 0)

(declaim (inline check-sql-routine-call-depth))

(defun check-sql-routine-call-depth ()
  (when (>= *sql-routine-call-depth* 64)
    (ereport "54001" "SQL routine stack depth limit exceeded")))

(defun scalar-routine-source-type (targets result-type)
  "Validate a scalar SQL result descriptor and return its input type."
  (let ((source-type (getf (first targets) :type)))
    (unless (and targets (null (rest targets))
                 (sql-assignment-coercion-p source-type result-type))
      (ereport "42P13" "return type mismatch in function declared to return ~a"
               (sql-type-display-name result-type)))
    source-type))

(defparameter *simple-sql-routine-evaluators* (make-hash-table :test #'eq :weakness :key)
  "Evaluators for dependency-free scalar expressions keyed by routine descriptor.")

(defun scalar-select-keeps-row-p (key count)
  "Recognize literal row counts that preserve a source-free SELECT's single row.
Leave dynamic counts, invalid ranges and suppressed rows to the iterator."
  (when (member key '(:limit :offset))
    (let ((value (if (and (consp count) (eq (first count) :const)) (second count) count)))
      (or (eq value +null+)
          (and (integerp value)
               (if (eq key :offset) (zerop value) (<= 1 value +int8-max+)))))))

(defmacro with-sql-routine-analysis ((routine input-collation) &body body)
  "Analyze a SQL body with its declared parameters, independent of
the caller's bound parameter values and procedural variables."
  `(let* ((*plpgsql-execution-p* nil)
          (*sql-routine-parse-context* ,routine)
          (*sql-routine-input-collation* ,input-collation)
          (*query-parameter-types* (coerce (pg-routine-argument-types *sql-routine-parse-context*) 'vector))
          (*query-parameter-values* nil))
     ,@body))

(defun prepare-simple-sql-routine-expression (routine &optional input-collation execution-p)
  "Retain the typed expression of one source-free SELECT.
Execution may ignore literal counts that keep the row. Portal inlining
still rejects LIMIT and OFFSET to preserve routine replacement behavior."
  (let* ((statements (parsed-stored-routine-body routine))
         (statement (first statements))
         (targets (getf statement :targets)))
    (when (and (null (rest statements)) (eq (getf statement :type) :select)
               (null (rest targets))
               (loop for (key value) on statement by #'cddr
                     always (or (null value) (member key '(:type :targets))
                                (and execution-p (scalar-select-keeps-row-p key value))))
               (simple-scalar-expression-p (getf (first targets) :expr)))
      (with-sql-routine-analysis (routine input-collation)
        ;; Index validation already holds the writer lock. The admitted
        ;; SELECT has no sources or plan-dependent expression nodes.
        (let* ((query (if (sb-thread:holding-mutex-p *write-lock*)
                          (prepare-select-internal statement)
                          (query-plan-prepared (plan-select-query statement))))
               (prepared (getf query :targets))
               (expression (getf (first prepared) :expr)))
          (when (simple-scalar-expression-p expression t)
            (scalar-routine-source-type prepared (pg-routine-result-type routine))
            (values expression (or (getf statement :offset) (getf statement :limit)))))))))

(defun cheap-repeated-routine-argument-p (argument)
  "Recognize cheap immutable inputs for portal descriptor retention.
C's scalar SQL inliner allows up to ten operator costs for repeated inputs.
The simple-expression subset excludes calls, subplans and contextual operations."
  (or (member (first argument) '(:col :const :parameter))
      (and (simple-scalar-expression-p argument t t)
           (let ((operators 0))
             (not (some-local-plan-expression
                   (lambda (node walk)
                     (declare (ignore walk))
                     (and (member (first node) '(:binop :concat :cast :unary))
                          (> (incf operators) 10)))
                   argument))))))

(defun sql-inline-unused-arguments (routine arguments expression)
  "Return the mask of unused inputs, or NIL if substitution could duplicate
an expensive input or omit a required evaluation."
  (unless (and (every #'identity arguments)
               (not (some-local-plan-expression
                     (lambda (node walk)
                       (declare (ignore walk))
                       (eq (first node) :case-test))
                     arguments)))
    (return-from sql-inline-unused-arguments nil))
  (let ((uses (make-array (length arguments) :initial-element 0)))
    (some-local-plan-expression
     (lambda (node walk)
       (declare (ignore walk))
       (when (eq (first node) :parameter)
         (incf (aref uses (1- (second node)))))
       nil)
     expression)
    (loop with unused = 0
          for argument in arguments for count across uses for index from 0
          do (cond ((zerop count)
                    (when (pg-routine-strict-p routine)
                      (return-from sql-inline-unused-arguments nil))
                    ;; C folds arguments before inlining. Preserve constant
                    ;; errors without evaluating volatile or row-dependent work.
                    (having-gate-value (having-gate-skeleton argument))
                    (setf unused (logior unused (ash 1 index))))
                   ((and (> count 1) (not (cheap-repeated-routine-argument-p argument)))
                    (return-from sql-inline-unused-arguments nil)))
          finally (return unused))))

(defun routine-planning-fallback (condition &optional fallback)
  "An optional analysis can defer an ordinary SQL error to execution.
Never discard a cancellation or a fatal condition during such a probe."
  (when (or (fatal-error-p condition) (equal (pg-error-sqlstate condition) "57014"))
    (error condition))
  fallback)

(defun portal-inline-sql-routine-p (routine arguments &optional input-collation)
  "Recognize source-free SQL bodies whose definition can belong to a portal plan.
The existing simple-expression compiler admits only immutable, strict operators.
Retain the descriptor only when repeated inputs meet C PostgreSQL's scalar
inlining rules for cost and volatility."
  (when (and (eq (pg-routine-language routine) :sql)
             (not (pg-routine-returns-set-p routine)))
    (let ((expression (handler-case (prepare-simple-sql-routine-expression routine input-collation)
                        (pg-error (e) (routine-planning-fallback e)))))
      (when (and expression (eq (expr-type expression) (pg-routine-result-type routine)))
        (let ((unused (sql-inline-unused-arguments routine arguments expression)))
          (when unused
            (values t unused
                    (and (null (rest arguments))
                         (eq (first expression) :parameter)
                         (eql (second expression) 1)
                         (eq (pg-routine-volatility routine) :immutable))
                    expression)))))))

(defvar *planning-bootstrap-routines* nil
  "Bootstrap routine OIDs whose bodies are being considered for inlining.")

(defun bind-bootstrap-routine-execution (call routine)
  "Plan a replacement body while retaining the original compiled dispatch when it cannot inline."
  (let ((oid (pg-routine-oid routine)))
    (multiple-value-bind (native metadata) (sql-native-procedure-by-oid oid)
      (when native
        (let ((fixed-p (member (seventh metadata) '(nil :internal)))
              (arguments (third call)))
          (setf (getf (cdddr call) :bootstrap-routine-oid) oid)
          (when fixed-p
            (setf (getf (cdddr call) :bootstrap-fixed-p) t))
          (unless (or *select-analysis-only-p*
                      (pg-routine-returns-set-p routine)
                      (eq (pg-routine-result-type routine) :record)
                      (member oid *planning-bootstrap-routines*)
                      (member *persistent-expression-context* '(:routine-default :table-expression))
                      (and fixed-p (eq (pg-routine-volatility routine) :immutable)
                           (every #'immutable-literal-expression-p arguments)))
            (let ((*planning-bootstrap-routines* (cons oid *planning-bootstrap-routines*)))
              (multiple-value-bind (admitted-p unused identity-p expression)
                  (portal-inline-sql-routine-p routine arguments
                                               (getf (cdddr call) :routine-input-collation))
                (declare (ignore identity-p))
                (when admitted-p
                  (setf (getf (cdddr call) :portal-inline-routine) routine
                        (getf (cdddr call) :bootstrap-inline-evaluator)
                        (bind-simple-scalar-expression expression))
                  (when (plusp unused)
                    (setf (getf (cdddr call) :portal-inline-unused-arguments) unused))))))))))
  call)

(defun make-simple-sql-routine-evaluator
    (routine expression &optional (argument-layout :list) concat-length-p)
  (when expression
    (multiple-value-bind (evaluate measure)
        (bind-simple-scalar-expression expression argument-layout concat-length-p)
      (let ((source (expr-type expression))
            (target (pg-routine-result-type routine)))
        (values
         ;; Integer arithmetic checks its result width at the operator boundary.
         ;; A text Var or literal can share storage and must be copied.
         (cond ((and (eq source target)
                     (member target '(:int2 :int4 :int8))
                     (eq (first expression) :binop))
                evaluate)
               ((and (member source '(:text :varchar))
                     (member (first expression) '(:parameter :const)))
                (lambda (arguments)
                  (sql-cast-value (copy-query-datum (funcall evaluate arguments)) source target -1)))
               (t
                (lambda (arguments)
                  (sql-cast-value (funcall evaluate arguments) source target -1))))
         measure)))))

(defvar *select-routine-evaluator-cache* nil
  "Last scalar evaluator within one SELECT slice, or NIL outside a slice.")

(defun compile-cached-scalar-select (routine)
  "Preserve the first iterator interrupt check for newly admitted SELECTs.
Volatile calls poll inside their fresh snapshot. Plain stable calls have
always evaluated directly in the caller's snapshot."
  (multiple-value-bind (expression row-count)
      (prepare-simple-sql-routine-expression routine nil t)
    (let ((evaluate (make-simple-sql-routine-evaluator routine expression)))
      (if (and evaluate row-count (not (eq (pg-routine-volatility routine) :volatile)))
          (lambda (inputs)
            (check-for-interrupts)
            (funcall evaluate inputs))
          evaluate))))

(defun shared-simple-sql-routine-evaluator (routine table)
  (multiple-value-bind (cached present)
      (sb-thread:with-mutex (*parsed-routine-body-lock*)
        (gethash routine table))
    (if present cached
        (let ((evaluator
                (when (and (member (pg-routine-result-type routine) '(:int2 :int4 :int8 :text :varchar))
                           (every (lambda (type) (member type '(:int2 :int4 :int8 :text :varchar)))
                                  (pg-routine-argument-types routine)))
                  (handler-case (compile-cached-scalar-select routine)
                    (pg-error (e) (routine-planning-fallback e))))))
          (sb-thread:with-mutex (*parsed-routine-body-lock*)
            (setf (gethash routine table) evaluator))))))

(defun simple-sql-routine-evaluator (routine)
  (unless *statement-statistics-store*
    (let ((entry *select-routine-evaluator-cache*)
          (table *simple-sql-routine-evaluators*))
      (if (and (consp entry) (eq routine (first entry)) (eq table (second entry)))
          (cddr entry)
          (let ((evaluator (shared-simple-sql-routine-evaluator routine table)))
            (when entry
              (setf *select-routine-evaluator-cache* (list* routine table evaluator)))
            evaluator)))))

(declaim (inline simple-sql-routine-collation-p))

(defun simple-sql-routine-collation-p (input-collation)
  "The simple evaluator analyzes its body under the default collation."
  (or (null input-collation)
      (= input-collation (sql-type-collation-oid :text))))

(defun make-portal-unary-routine-evaluator (routine expression)
  "Bind a portal expression already analyzed under the caller's collation."
  (let ((types (pg-routine-argument-types routine)))
    (when (and (not *statement-statistics-store*)
               (not (eq (pg-routine-volatility routine) :volatile))
               (consp types) (null (rest types))
               (member (first types) '(:int2 :int4 :int8 :text :varchar))
               (member (pg-routine-result-type routine) '(:int2 :int4 :int8 :text :varchar)))
      (let ((concat-length-p (and (eq (pg-routine-volatility routine) :immutable)
                                  (eq (first expression) :concat)
                                  (eq (expr-type expression) :text)
                                  (eq (pg-routine-result-type routine) :text)))
            (strict-p (pg-routine-strict-p routine)))
        (multiple-value-bind (evaluate measure)
            (make-simple-sql-routine-evaluator routine expression :scalar concat-length-p)
          (when evaluate
            (flet ((call-checked (function value &optional mode)
                     (if (and strict-p (eq value +null+))
                         +null+
                         (progn
                           (check-sql-routine-call-depth)
                           (if mode (funcall function value mode) (funcall function value))))))
              (declare (inline call-checked))
              (values (lambda (value) (call-checked evaluate value))
                      (when measure
                        (lambda (value mode) (call-checked measure value mode)))))))))))

(defun current-index-inline-mask (routine call binding)
  "Keep omitted arguments unevaluated after a routine catalog change."
  (when routine
    (let ((original-mask (cdr binding)))
      (if (= (car binding) (pg-routine-generation routine))
          original-mask
          (multiple-value-bind (admitted-p mask)
              (portal-inline-sql-routine-p routine (third call))
            (when (and admitted-p (= (logand mask original-mask) original-mask))
              mask))))))
