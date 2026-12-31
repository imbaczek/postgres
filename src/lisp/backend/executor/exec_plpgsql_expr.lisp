;;;; Evaluate PL/pgSQL expressions and manage invocation-local variables.

(in-package #:pg)

(defvar *plpgsql-routine* nil)

(defvar *plpgsql-found-variable* nil)

(defvar *plpgsql-row-count* 0
  "Processed rows for GET DIAGNOSTICS, local to one PL/pgSQL invocation.")

(defvar *plpgsql-return-tag* nil)

(defvar *plpgsql-result-receiver* nil
  "Accept detached values, or checked fixed rows when borrowing is enabled.")

(defvar *plpgsql-result-receiver-borrows-rows-p* nil
  "Whether the current receiver accepts a checked fixed row with a second argument of T.")

(defvar *plpgsql-result-wire-text-slots* nil
  "Result fields whose terminal receiver can consume UTF-8 bytes.")

(defvar *plpgsql-result-variables* nil
  "The invocation's output parameters, even when a nested block shadows their names.")

(defvar *plpgsql-expected-record-fields* nil
  "Column definitions supplied by the FROM caller of the current RECORD routine.")

(defun own-plpgsql-syntax (syntax)
  "Detach syntax that may be retained or mutated after leaving the procedural executor.
Stored routines share the validated control-flow tree. Anonymous blocks already
own their syntax."
  (if *plpgsql-routine* (copy-stored-routine-syntax syntax) syntax))

(defstruct plpgsql-loop-expression-cache
  variables
  settings
  expressions)

(defvar *plpgsql-loop-expressions* nil
  "The expression cache for the current loop's lexical bindings.")

(declaim (inline current-plpgsql-loop-expression-cache))

(defun current-plpgsql-loop-expression-cache ()
  "Return the current cache when it owns the active lexical bindings."
  (when (and *plpgsql-loop-expressions*
             (eq (plpgsql-loop-expression-cache-variables *plpgsql-loop-expressions*)
                 *plpgsql-variables*))
    *plpgsql-loop-expressions*))

(defun analyze-plpgsql-integer-expression (syntax boolean-p)
  "Analyze integer expressions over live local bindings.
Only operators whose analysis depends on integer operand types are eligible.
Calls, casts, and expressions with SQL parameters retain normal SQL analysis."
  (let ((variables nil) (names nil))
    (labels ((parameterize (node)
               (case (first node)
                 (:const
                  (when (and (integerp (second node)) (null (cddr node)))
                    (copy-list node)))
                 (:column
                  (when (null (cddr node))
                    (let ((variable (find-plpgsql-variable (second node))))
                      (when (and variable (member (plpgsql-variable-type variable)
                                                  '(:int2 :int4 :int8)))
                        (push variable variables)
                        (push (second node) names)
                        (list :parameter (length variables))))))
                 (:binop
                  (when (member (second node) '("+" "-" "*" "/" "%" "=" "<>" "<" ">" "<=" ">=")
                                :test #'string=)
                    (let ((left (parameterize (third node)))
                          (right (parameterize (fourth node))))
                      (when (and left right)
                        (list :binop (second node) left right))))))))
      (let ((raw (parameterize syntax)))
        (when raw
          (let* ((bindings (coerce (nreverse variables) 'vector))
                 (*query-parameter-types* (map 'vector #'plpgsql-variable-type bindings))
                 (expression (analyze-expr raw nil)))
            (values (if boolean-p (coerce-boolean-expression expression "PL/pgSQL condition") expression)
                    bindings (coerce (nreverse names) 'vector))))))))

(defparameter *plpgsql-value-expression-templates*
  (make-hash-table :test 'eq :weakness :key :synchronized t))

(defparameter *plpgsql-condition-expression-templates*
  (make-hash-table :test 'eq :weakness :key :synchronized t))

(defun shared-plpgsql-integer-expression-template (cache syntax boolean-p)
  "Share typed syntax and its result type without retaining any invocation's variables."
  (multiple-value-bind (entry present-p) (gethash syntax cache)
    (if present-p
        entry
        (setf (gethash syntax cache)
              (multiple-value-bind (typed bindings names)
                  (analyze-plpgsql-integer-expression syntax boolean-p)
                (when typed
                  (list typed names (map 'vector #'plpgsql-variable-type bindings)
                        (when (simple-scalar-expression-p typed t)
                          (bind-simple-scalar-expression typed :vector))
                        (expr-type typed))))))))

(defvar *select-plpgsql-template-cache* nil
  "Typed templates used by the current SELECT slice, initialized on first lookup.")
(defun plpgsql-integer-expression-template (syntax boolean-p)
  "Reuse typed templates within one SELECT slice without taking the shared table lock."
  (let* ((cache (if boolean-p *plpgsql-condition-expression-templates*
                    *plpgsql-value-expression-templates*))
         (local (if (eq *select-plpgsql-template-cache* :pending)
                    (setf *select-plpgsql-template-cache* (make-hash-table :test 'eq :size 8))
                    *select-plpgsql-template-cache*))
         (entry (and local (gethash syntax local))))
    ;; Table identity distinguishes condition and value templates and invalidates
    ;; entries after table replacement, including cached NIL templates.
    (if (eq cache (car entry))
        (cdr entry)
        (let ((template (shared-plpgsql-integer-expression-template cache syntax boolean-p)))
          (when (and local (or entry (< (hash-table-count local) 64)))
            (setf (gethash syntax local) (cons cache template)))
          template))))

(defun plpgsql-template-bindings (names types &optional read-values-p output)
  "Rebind parameters in OUTPUT, or allocate an owned vector for a cached plan."
  (let ((bindings (or output (make-array (length names)))))
    (dotimes (slot (length names) bindings)
      (let ((variable (find-plpgsql-variable (svref names slot))))
        (unless (and variable (eq (svref types slot) (plpgsql-variable-type variable)))
          (return-from plpgsql-template-bindings nil))
        (setf (svref bindings slot) (if read-values-p (plpgsql-variable-value variable) variable))))))

(declaim (inline eval-plpgsql-integer-values))

(defun eval-plpgsql-integer-values (expression values evaluator result-type)
  (values (if evaluator
              (funcall evaluator values)
              (let ((*query-parameter-values* values)) (eval-expr expression #())))
          result-type))

(defun make-plpgsql-integer-evaluator (expression bindings evaluator result-type)
  "Return a closure that reads live local variables and returns a value and SQL type."
  (if (plpgsql-variable-p bindings)
      (lambda ()
        (let ((values (make-array 1 :initial-element (plpgsql-variable-value bindings))))
          ;; The evaluator only reads the slot, so a cached loop expression
          ;; needs to capture its variable but need not own an argument vector.
          (declare (dynamic-extent values))
          (eval-plpgsql-integer-values expression values evaluator result-type)))
      (let ((values (make-array (length bindings))))
        (lambda ()
          (dotimes (slot (length bindings))
            (setf (svref values slot) (plpgsql-variable-value (svref bindings slot))))
          (eval-plpgsql-integer-values expression values evaluator result-type)))))

(defun prepare-plpgsql-integer-expression (syntax boolean-p)
  (if *plpgsql-routine*
      (let ((template (plpgsql-integer-expression-template syntax boolean-p)))
        (when template
          (destructuring-bind (typed names types evaluator result-type) template
            (let* ((size (length names))
                   (bindings (if (= size 1)
                                 (let ((variable (find-plpgsql-variable (svref names 0))))
                                   (when (and variable (eq (plpgsql-variable-type variable) (svref types 0)))
                                     variable))
                                 (plpgsql-template-bindings names types))))
              (when bindings
                (make-plpgsql-integer-evaluator typed bindings evaluator result-type))))))
      (multiple-value-bind (typed bindings) (analyze-plpgsql-integer-expression syntax boolean-p)
        (when typed
          (make-plpgsql-integer-evaluator typed bindings nil (expr-type typed))))))

(defun eval-transient-plpgsql-integer-expression (syntax boolean-p)
  "Evaluate a one-shot cached expression without retaining a bound plan."
  (let ((template (plpgsql-integer-expression-template syntax boolean-p)))
    (when template
      (destructuring-bind (expression names types evaluator result-type) template
        (flet ((evaluate (values)
                 (when (plpgsql-template-bindings names types t values)
                   (multiple-value-bind (value type)
                       (eval-plpgsql-integer-values expression values evaluator result-type)
                     (values value type t)))))
          (declare (inline evaluate))
          (if (<= (length names) 32)
              (let ((values (make-array (length names))))
                ;; Integer evaluators only read individual slots and never retain the vector.
                (declare (dynamic-extent values))
                (evaluate values))
              ;; Bound stack use even for large user-supplied expressions.
              (evaluate (make-array (length names)))))))))

(defun call-with-plpgsql-statement-snapshot (function)
  (declare (dynamic-extent function))
  (let ((*subquery-execution-active-p* nil))
    (if *plpgsql-routine*
        (call-with-sql-routine-statement *plpgsql-routine* function)
        (call-with-fresh-routine-snapshot function))))

(defun read-plpgsql-select-row (query strict-p &key drain-p found-variable)
  "Copy the first result and check cardinality. Dynamic EXECUTE drains all rows."
  (with-admitted-routine-select (plan targets relations) (plan-select-query query)
    (let ((row nil) (count 0))
      (map-query-plan-rows
       plan relations
       (lambda (result)
         (incf count)
         (cond (row (unless drain-p :stop))
               (t (setf row (copy-query-datum (car result)))
                  (unless (or strict-p drain-p) :stop)))))
      ;; SPI publishes the count before STRICT can transfer to an exception handler.
      ;; Scalar expression subqueries must leave the preceding statement's count alone.
      (when (or found-variable drain-p) (setf *plpgsql-row-count* count))
      (when found-variable
        (setf (plpgsql-variable-value found-variable) (not (null row))))
      (when strict-p
        (cond ((null row) (ereport "P0002" "query returned no rows"))
              ((> count 1) (ereport "P0003" "query returned more than one row"))))
      (values row targets))))

(defun plpgsql-expression-needs-snapshot-p (expression)
  "Recognize calls that can observe prior writes by the current invocation."
  (and *backend*
       (or (null *plpgsql-routine*) (eq (pg-routine-volatility *plpgsql-routine*) :volatile))
       (some-local-plan-expression
        (lambda (node walk)
          (declare (ignore walk))
          (and (eq (first node) :func)
               (or (getf (cdddr node) :routine-oid)
                   (not (eq (analyzed-native-call-volatility node) :immutable)))))
        expression)))

(defun eval-plpgsql-expression (syntax &optional boolean-p)
  ;; A bare int4 literal needs no plan or lexical bindings. In particular,
  ;; loop bounds and local initializers may evaluate it on every invocation.
  (when (and (not boolean-p)
             (eq (first syntax) :const)
             (null (cddr syntax))
             (typep (second syntax) '(signed-byte 32)))
    (return-from eval-plpgsql-expression (values (second syntax) :int4)))
  (cond ((current-plpgsql-loop-expression-cache)
         (let* ((entry (assoc syntax (plpgsql-loop-expression-cache-expressions *plpgsql-loop-expressions*)
                              :test #'eq))
                (evaluator (if entry
                               (cdr entry)
                               (let ((evaluator (prepare-plpgsql-integer-expression syntax boolean-p)))
                                 (push (cons syntax evaluator)
                                       (plpgsql-loop-expression-cache-expressions *plpgsql-loop-expressions*))
                                 evaluator))))
           (when evaluator
             (return-from eval-plpgsql-expression (funcall evaluator)))))
        (*plpgsql-routine*
         (multiple-value-bind (value type handled-p)
             (eval-transient-plpgsql-integer-expression syntax boolean-p)
           (when handled-p
             (return-from eval-plpgsql-expression (values value type))))))
  (let* ((syntax (own-plpgsql-syntax syntax))
         (expression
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
    (values (if (plpgsql-expression-needs-snapshot-p typed)
                (call-with-plpgsql-statement-snapshot (lambda () (eval-expr typed #())))
                (eval-expr typed #()))
            (expr-type typed))))

(declaim (inline plpgsql-integer-fits-p))

(defun plpgsql-integer-fits-p (value source target)
  "Recognize an integer assignment or loop bound needing no copy or conversion."
  (and (member source '(:int2 :int4 :int8))
       (case target
         (:int2 (typep value '(signed-byte 16)))
         (:int4 (typep value '(signed-byte 32)))
         (:int8 (typep value '(signed-byte 64))))))

(defun plpgsql-cast-value (value source target typmod)
  (cond ((eq value +null+) +null+)
        ((sql-assignment-coercion-p source target) (sql-cast-value value source target typmod))
        (t (sql-cast-value (value->text value source) :text target typmod))))

(defun plpgsql-assign-record (value oid)
  "Like exec_move_row, match by position, filling missing fields and ignoring excess ones."
  (unless (sql-record-p value)
    (ereport "0A000" "input of anonymous composite types is not implemented"))
  (if oid
      (let* ((fields (named-row-fields oid))
             (row (make-array (length fields) :initial-element +null+)))
        (loop for (nil type typmod) in fields
              for (nil source) in (sql-record-fields value)
              for item across (sql-record-values value)
              for position from 0
              do (setf (aref row position) (plpgsql-cast-value item source type typmod)))
        (make-sql-record :fields fields :values row))
      value))

(defun plpgsql-target-variable (reference)
  (let ((variable (if (consp reference)
                      (find-plpgsql-variable (cdr reference) (car reference))
                      (find-plpgsql-variable reference))))
    (unless variable (ereport "42601" "\"~a\" is not a known variable" (plpgsql-target-name reference)))
    (when (plpgsql-variable-constant-p variable)
      (ereport "22005" "variable \"~a\" is declared CONSTANT" (plpgsql-target-name reference)))
    variable))

(defvar *plpgsql-argument-values* nil
  "The invocation's mutable arguments, independent of EXECUTE USING parameters.")

(defun assign-plpgsql-variable (variable value source)
  "Store VALUE and update any positional alias. Fitting integers need no conversion."
  (let* ((target (plpgsql-variable-type variable))
         (coerced (if (or (eq value +null+)
                          (plpgsql-integer-fits-p value source target))
                      value
                      (if (eq target :record)
                          (plpgsql-assign-record (copy-query-datum value) (plpgsql-variable-row-type-oid variable))
                          (plpgsql-cast-value (copy-query-datum value) source target
                                              (plpgsql-variable-typmod variable)))))
         (slot (plpgsql-variable-argument-slot variable)))
    (setf (plpgsql-variable-value variable) coerced)
    (when slot (setf (svref *plpgsql-argument-values* slot) coerced))))

(defvar *plpgsql-variable-pool* nil
  "Cell workspace for the current SELECT slice, initialized on its first PL/pgSQL call.")
(defvar *plpgsql-variable-pool-position* 0)
(declaim (type fixnum *plpgsql-variable-pool-position*))
(defun release-plpgsql-variables (start)
  (declare (type fixnum start))
  (let ((pool *plpgsql-variable-pool*))
    (loop for index of-type fixnum from start below *plpgsql-variable-pool-position*
          do (setf (plpgsql-variable-value (svref pool index)) nil))
    (setf *plpgsql-variable-pool-position* start)))

(defmacro with-plpgsql-variable-pool-scope (&body body)
  "Keep cells live through nested execution, including nonlocal exits."
  (let ((start (gensym "START")))
    `(let ((,start *plpgsql-variable-pool-position*))
       (when (eq *plpgsql-variable-pool* :pending)
         (setf *plpgsql-variable-pool* (make-array 32 :initial-element nil)))
       (unwind-protect (progn ,@body)
         (when (< ,start *plpgsql-variable-pool-position*)
           (release-plpgsql-variables ,start))))))

(declaim (inline borrow-plpgsql-variable))

(defun borrow-plpgsql-variable (&key name qualifier type typmod value collation-oid
                                  argument-slot positional-name constant-p row-type-oid)
  (let ((pool *plpgsql-variable-pool*)
        (position *plpgsql-variable-pool-position*))
    (if (and pool (< position (length (the simple-vector pool))))
        (let ((cell (or (svref pool position)
                        (setf (svref pool position) (make-plpgsql-variable)))))
          (setf (plpgsql-variable-name cell) name
                (plpgsql-variable-qualifier cell) qualifier
                (plpgsql-variable-type cell) type
                (plpgsql-variable-typmod cell) typmod
                (plpgsql-variable-value cell) value
                (plpgsql-variable-collation-oid cell) collation-oid
                (plpgsql-variable-argument-slot cell) argument-slot
                (plpgsql-variable-positional-name cell) positional-name
                (plpgsql-variable-row-type-oid cell) row-type-oid
                (plpgsql-variable-constant-p cell) constant-p)
          (incf *plpgsql-variable-pool-position*)
          cell)
        (make-plpgsql-variable :name name :qualifier qualifier :type type
                               :typmod typmod :value value :collation-oid collation-oid
                               :constant-p constant-p :row-type-oid row-type-oid
                               :argument-slot argument-slot :positional-name positional-name))))

(defun initialize-plpgsql-block-variables (declarations qualifier)
  (let ((names nil))
    (dolist (declaration declarations)
      (destructuring-bind (name type typmod default &optional collation constant-p) declaration
        (when (member name names :test #'equal)
          (ereport "42601" "duplicate declaration of variable \"~a\"" name))
        (push name names)
        (let ((variable (borrow-plpgsql-variable :name name :qualifier qualifier
                                                 :type (if (named-row-syntax-p type) :record type) :typmod typmod :value +null+
                                                 :collation-oid collation :constant-p constant-p
                                                 :row-type-oid (when (named-row-syntax-p type) (resolve-named-row-type type)))))
          (when default
            (multiple-value-bind (value source) (eval-plpgsql-expression default)
              (assign-plpgsql-variable variable value source)))
          (push variable *plpgsql-variables*))))))

(defun plpgsql-direct-variable-source (syntax)
  "Resolve an unqualified variable reference without constructing an expression plan."
  (when (and *plpgsql-execution-p* (eq (first syntax) :column)
             (stringp (second syntax)) (null (cddr syntax)))
    (find-plpgsql-variable (second syntax))))
