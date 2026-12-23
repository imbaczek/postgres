;;;; exec_plpgsql.lisp -- PL/pgSQL statements and routine execution.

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

(defvar *plpgsql-loop-tag* nil)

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
                        (when (simple-routine-expression-p typed t)
                          (make-simple-routine-expression-evaluator typed :vector))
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

(defun plpgsql-target-name (reference)
  (if (consp reference)
      (format nil "~a.~a" (car reference) (cdr reference))
      reference))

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
                          (and (member source '(:int2 :int4 :int8))
                               (case target
                                 (:int2 (typep value '(signed-byte 16)))
                                 (:int4 (typep value '(signed-byte 32)))
                                 (:int8 (typep value '(signed-byte 64))))))
                      value
                      (if (eq target :record)
                          (plpgsql-assign-record (copy-subquery-value value) (plpgsql-variable-row-type-oid variable))
                          (plpgsql-cast-value (copy-subquery-value value) source target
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

(defun plpgsql-raise-message (format-text arguments)
  "Format a parsed RAISE message, consuming its validated arguments in order."
  (with-output-to-string (output)
    (loop for index from 0 below (length format-text)
          for character = (char format-text index)
          do (cond
               ((char/= character #\%) (write-char character output))
               ((and (< (1+ index) (length format-text))
                     (char= #\% (char format-text (1+ index))))
                (incf index)
                (write-char #\% output))
               (t
                (multiple-value-bind (value type) (eval-plpgsql-expression (pop arguments))
                  (write-string (if (eq value +null+) "<NULL>" (value->text value type))
                                output)))))))

(defun execute-plpgsql-raise (ast)
  "Evaluate RAISE diagnostics in statement order, then signal the condition."
  (let ((state (getf ast :state))
        (name (getf ast :condition-name))
        (message (when (getf ast :format)
                   (plpgsql-raise-message (getf ast :format) (getf ast :arguments))))
        (detail nil)
        (hint nil))
    (dolist (option (getf ast :options))
      (multiple-value-bind (value type) (eval-plpgsql-expression (cdr option))
        (when (eq value +null+)
          (ereport "22004" "RAISE statement option cannot be null"))
        (let ((text (value->text value type))
              (kind (car option)))
          (when (ecase kind (:errcode state) (:message message) (:detail detail) (:hint hint))
            (ereport "42601" "RAISE option already specified: ~a" (symbol-name kind)))
          (ecase kind
            (:errcode
             (setf name text
                   state (cond ((string= text "00000") nil)
                               ((plpgsql-sqlstate-code-p text) text)
                               (t (or (cdr (assoc text *plpgsql-condition-sqlstates* :test #'string=))
                                      (ereport "42704" "unrecognized exception condition ~s" text))))))
            (:message (setf message text))
            (:detail (setf detail text))
            (:hint (setf hint text))))))
    (let ((severity (getf ast :severity)))
      (if severity
          (when *output-stream*
            (send-notice *output-stream* (or message name "00000") severity
                         (or state (if (string= severity "WARNING") "01000" "00000"))
                         detail hint))
          ;; An exception can retain a code from cached syntax or the condition table.
          (let ((sqlstate (copy-seq (or state "P0001"))))
            (ereport sqlstate "~a" (or message name sqlstate) :detail detail :hint hint))))))

(defun read-plpgsql-select-row (query strict-p &key drain-p found-variable)
  "Copy the first result and check cardinality; dynamic EXECUTE drains all rows."
  (let* ((plan (plan-select-query query))
         (targets (getf (query-plan-prepared plan) :targets))
         (row nil)
         (count 0))
    (call-with-admitted-select-plan
     plan (lambda (relations)
            (map-query-plan-rows
             plan relations
             (lambda (result)
               (incf count)
               (cond (row
                      (unless drain-p :stop))
                     (t
                      (setf row (copy-subquery-value (car result)))
                      (unless (or strict-p drain-p) :stop)))))))
    ;; SPI publishes the count before STRICT can transfer to an exception handler.
    ;; Scalar expression subqueries must leave the preceding statement's count alone.
    (when (or found-variable drain-p) (setf *plpgsql-row-count* count))
    (when found-variable
      (setf (plpgsql-variable-value found-variable) (not (null row))))
    (when strict-p
      (cond ((null row) (ereport "P0002" "query returned no rows"))
            ((> count 1) (ereport "P0003" "query returned more than one row"))))
    (values row targets)))

(defun assign-plpgsql-select-row (variables row targets)
  (loop for variable in variables for column from 0
        for target = (nth column targets)
        for value = (if (and row target) (aref row column) +null+)
        do (assign-plpgsql-variable variable value (getf target :type))))

(defun execute-plpgsql-select-into (ast)
  (let ((variables (mapcar #'plpgsql-target-variable (getf ast :names))))
    (multiple-value-bind (row targets)
        (read-plpgsql-select-row (own-plpgsql-syntax (getf ast :query)) (getf ast :strict)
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

(defstruct plpgsql-execute-cache-entry
  query
  tokens
  syntax
  return-query-syntax
  return-query-call-plan)

(defvar *plpgsql-execute-cache* nil
  "Two recent short SQL strings, scanner output and eligible syntax templates for this invocation.")

(defvar *select-plpgsql-execute-cache* nil
  "Bounded raw EXECUTE syntax cache for the active SELECT slice.")

(defun find-plpgsql-execute-cache-entry (cache query)
  "Find QUERY in CACHE and promote the older entry on a hit."
  (let ((recent (car cache))
        (older (cdr cache)))
    (cond
      ((and recent (equal query (plpgsql-execute-cache-entry-query recent)))
       recent)
      ((and older (equal query (plpgsql-execute-cache-entry-query older)))
       (setf (car cache) older (cdr cache) recent)
       older))))

(defun plpgsql-execute-query-tokens (query)
  "Return QUERY's scanner output and its bounded raw syntax cache entry."
  (when (and *plpgsql-execute-cache* (<= (length query) 4096))
    (let* ((cache (cond ((eq *select-plpgsql-execute-cache* :pending)
                         (setf *select-plpgsql-execute-cache* (cons nil nil)))
                        (*select-plpgsql-execute-cache*)
                        ((eq *plpgsql-execute-cache* :pending)
                         (setf *plpgsql-execute-cache* (cons nil nil)))
                        (t *plpgsql-execute-cache*)))
           (entry (or (find-plpgsql-execute-cache-entry cache query)
                      (let ((new (make-plpgsql-execute-cache-entry
                                  :query (copy-seq query) :tokens (tokenize query))))
                        (setf (cdr cache) (car cache) (car cache) new)
                        new))))
      (values (plpgsql-execute-cache-entry-tokens entry) entry))))

(defun plpgsql-execute-cacheable-expression-p (expression)
  "Recognize raw expressions whose parsing requires no catalog resolution."
  (case (first expression)
    (:parameter (and (integerp (second expression)) (null (cddr expression))))
    (:const (and (null (cddr expression))
                 (or (stringp (second expression)) (integerp (second expression)))))
    (:cast (and (member (third expression) '(:int2 :int4 :int8 :text :varchar :bytea))
                (null (cddddr expression))
                (plpgsql-execute-cacheable-expression-p (second expression))))
    (:func (plpgsql-setting-literal-call-p expression))))

(defun plpgsql-execute-cacheable-syntax-p (statements)
  "Admit a single statement whose cached parse does not resolve catalog objects."
  (when (and statements (not (rest statements)))
    (let ((statement (first statements)))
      (or (eq (getf statement :type) :show)
          (and *select-plpgsql-execute-cache*
               (eq (getf statement :type) :call)
               (not (getf statement :variadic))
               (every (lambda (argument)
                        (or (eq (first argument) :parameter)
                            (equal argument (list :const +null+))))
                      (getf statement :arguments)))
          (let ((targets (plain-plpgsql-return-query-targets statement)))
            (and targets
                 (every (lambda (target)
                          (plpgsql-execute-cacheable-expression-p (getf target :expr)))
                        targets)))))))

(defun parse-plpgsql-execute-statements (query return-query-p)
  "Reuse private syntax templates for simple EXECUTE statements.
Parsing modes have separate entries. Copy any reused template because normal
planning and execution can specialize syntax. The second value identifies the
shared raw template when available."
  (multiple-value-bind (tokens entry) (plpgsql-execute-query-tokens query)
    ;; The PL/pgSQL source parser classifies parameter tokens differently.
    (when *plpgsql-source* (setf entry nil))
    (let ((cached (when entry
                    (if return-query-p
                        (plpgsql-execute-cache-entry-return-query-syntax entry)
                        (plpgsql-execute-cache-entry-syntax entry)))))
      (if (consp cached)
          (values (copy-stored-routine-syntax cached) entry)
          (let ((statements (parse-statements query :tokens tokens :return-query-p return-query-p)))
            (when (and entry (null cached))
              (setf cached (if (plpgsql-execute-cacheable-syntax-p statements)
                               (copy-stored-routine-syntax statements)
                               :uncacheable))
              (if return-query-p
                  (setf (plpgsql-execute-cache-entry-return-query-syntax entry) cached)
                  (setf (plpgsql-execute-cache-entry-syntax entry) cached)))
            ;; The initial parse can borrow literal strings from the token cache.
            (if (consp cached)
                (values (copy-stored-routine-syntax cached) entry)
                statements))))))

(defmacro with-plpgsql-execute-context ((types values) &body body)
  `(let ((*query-parameter-types* ,types)
         (*query-parameter-values* ,values)
         (*sql-routine-parse-context* nil)
         (*plpgsql-execution-p* nil))
     ,@body))

(defun call-with-plpgsql-execute-statements (ast function)
  "Evaluate the SQL string and USING values once before entering dynamic SQL scope."
  (declare (dynamic-extent function))
  (multiple-value-bind (value type) (eval-plpgsql-expression (getf ast :expression))
    (when (eq value +null+) (ereport "22004" "query string argument of EXECUTE is null"))
    (let ((query (value->text value type)))
      (multiple-value-bind (types values) (evaluate-plpgsql-execute-parameters (getf ast :using))
        (multiple-value-bind (statements entry)
            (parse-plpgsql-execute-statements query (eq (getf ast :type) :do-return-query))
          (with-plpgsql-execute-context (types values)
            (funcall function statements entry)))))))

(defun check-procedural-utility-volatility (routine command)
  (when (and routine (not (eq (pg-routine-volatility routine) :volatile)))
    (ereport "0A000" "~a is not allowed in a non-volatile function" command)))

(defun execute-plpgsql-dynamic-sql (ast)
  (let ((variables (mapcar #'plpgsql-target-variable (getf ast :names))))
    (call-with-plpgsql-execute-statements
     ast
     (lambda (statements entry)
       (declare (ignore entry))
       (unless (and statements (null (rest statements)))
         (ereport "0A000" "EXECUTE requires exactly one SQL statement"))
       (let* ((statement (first statements))
              (executor (scalar-routine-dml-executor statement)))
         (recovery-check-statement statement)
         (cond
           ((member (getf statement :type)
                    '(:begin :commit :rollback :savepoint :release-savepoint :rollback-to-savepoint))
            (ereport "0A000" "EXECUTE of transaction commands is not implemented"))
           ((eq (getf statement :type) :select)
            (if variables
                (multiple-value-bind (row targets)
                    (read-plpgsql-select-row statement (getf ast :strict) :drain-p t)
                  (assign-plpgsql-select-row variables row targets))
                (setf *plpgsql-row-count* (nth-value 1 (exec-perform statement)))))
           ((eq (getf statement :type) :call)
            (multiple-value-bind (row targets)
                (invoke-call-statement statement *plpgsql-routine* :dynamic)
              (setf *plpgsql-row-count* (if targets 1 0))
              (when variables
                (unless targets
                  (ereport "42601" "INTO used with a command that cannot return data"))
                (assign-plpgsql-select-row variables row targets))))
           ((eq (getf statement :type) :do)
            (execute-inline-plpgsql nil statement t)
            (setf *plpgsql-row-count* 0)
            (when variables
              (ereport "42601" "INTO used with a command that cannot return data")))
           (executor
            (when (and *plpgsql-routine*
                       (not (eq (pg-routine-volatility *plpgsql-routine*) :volatile)))
              (ereport "0A000" "write commands are not allowed in a non-volatile function"))
            (if (and variables (getf statement :returning))
                (call-with-routine-dml-returning
                 executor statement
                 :receiver
                 (lambda (spool targets tag count)
                   (declare (ignore tag))
                   (assign-plpgsql-dml-returning spool targets count variables (getf ast :strict) :dynamic-p t))
                 :retained-rows 1)
                (progn
                  (setf *plpgsql-row-count*
                        (nth-value 1 (call-with-routine-dml-returning
                                      executor statement :receiver (constantly nil) :retained-rows 0)))
                  (when variables
                    (ereport "42601" "INTO used with a command that cannot return data"))))
            nil)
           (t (ereport "0A000" "unsupported statement for PL/pgSQL EXECUTE"))))))))

(defvar *nonatomic-plpgsql-p* nil
  "Whether the current procedural invocation can start a new transaction.")

(defvar *plpgsql-transaction-segment* 0
  "Detect a transaction boundary when unwinding a nested statement snapshot.")

(defvar *procedural-wire-portal* nil
  "The current wire portal when an extended CALL or DO can end a transaction.")

(defvar *preserved-procedural-wire-portal* nil
  "Keep the executing CALL or DO portal alive during an internal transaction boundary.")

(defvar *plpgsql-subtransaction-depth* 0)

(defun execute-plpgsql-transaction-end (ast)
  "End the current transaction and begin the next segment of this invocation."
  (let ((commit-p (eq (getf ast :type) :do-commit)))
    (unless *nonatomic-plpgsql-p*
      (ereport "2D000" "invalid transaction termination"))
    (when (plusp *plpgsql-subtransaction-depth*)
      (ereport "2D000" "cannot ~a while a subtransaction is active" (if commit-p "commit" "roll back")))
    (let ((isolation (backend-isolation-level *backend*))
          (read-only (backend-read-only *backend*))
          (*preserved-procedural-wire-portal* *procedural-wire-portal*))
      ;; The registrations still belong to their lexical cleanup scopes. Retire
      ;; their old horizons now so those scopes cannot pin the next transaction.
      (dolist (registration *statement-snapshot-registrations*)
        (release-snapshot-registration registration))
      (incf *plpgsql-transaction-segment*)
      (setf *current-snapshot* nil)
      (if commit-p
          (commit-transaction)
          (progn
            (abort-transaction)
            (restore-session-settings nil)))
      (let ((chain-p (getf ast :chain-p)))
        (begin-query-transaction
         :implicit-query-block-p (not (null *procedural-wire-portal*))
         :isolation-level (if chain-p isolation :read-committed)
         :read-only (or (recovery-in-progress-p) (and chain-p read-only)))))))

(defun call-with-fresh-routine-snapshot (function)
  "Advance the command ID, run FUNCTION and restore the caller's snapshot."
  (declare (dynamic-extent function))
  (let ((saved-snapshot (backend-snapshot *backend*))
        (segment *plpgsql-transaction-segment*)
        (*statement-snapshot-override* nil))
    (unwind-protect
         (with-statement-snapshot
             (snapshot (lambda (registration) (statement-start registration t)))
           (funcall function))
      (if (= segment *plpgsql-transaction-segment*)
          (setf (backend-snapshot *backend*) saved-snapshot)
          ;; The inner snapshot binding has unwound to a retired horizon.
          (setf *current-snapshot* nil)))))

(defun call-with-plpgsql-statement-snapshot (function)
  (declare (dynamic-extent function))
  (let ((*subquery-execution-active-p* nil))
    (if *plpgsql-routine*
        (call-with-sql-routine-statement *plpgsql-routine* function)
        (call-with-fresh-routine-snapshot function))))

(defun assign-plpgsql-dml-returning (spool targets count variables strict-p &key dynamic-p)
  "Assign the first returned row under static or dynamic cardinality rules."
  ;; Static SPI asks for at most two RETURNING rows when checking INTO.
  (setf *plpgsql-row-count* (if (and variables (not dynamic-p)) (min count 2) count))
  (let ((row nil))
    (unless dynamic-p
      (setf (plpgsql-variable-value *plpgsql-found-variable*) (plusp count))
      (unless variables
        (ereport "42601" "query has no destination for result data")))
    (cond ((and (> count 1) (or strict-p (not dynamic-p)))
           (ereport "P0003" "query returned more than one row"
                    :hint "Make sure the query returns a single row, for example by using LIMIT 1 with SELECT."))
          ((zerop count)
           (when strict-p (ereport "P0002" "query returned no rows")))
          (t (map-query-row-spool spool (lambda (values index)
                                          (declare (ignore index))
                                          (setf row values)
                                          :stop))))
    (assign-plpgsql-select-row variables row targets)))

(defun execute-plpgsql-dml (ast)
  "Run static procedural DML in the caller transaction and update FOUND."
  (let* ((statement (own-plpgsql-syntax (getf ast :statement)))
         (variables (mapcar #'plpgsql-target-variable (getf ast :names))))
    (when (and *plpgsql-routine*
               (not (eq (pg-routine-volatility *plpgsql-routine*) :volatile)))
      (ereport "0A000" "~a is not allowed in a non-volatile function"
               (symbol-name (getf statement :type))))
    (recovery-check-statement statement)
    (let* ((receiver (when (getf statement :returning)
                       (lambda (spool targets tag count)
                         (declare (ignore tag))
                         (assign-plpgsql-dml-returning spool targets count variables (getf ast :strict)))))
           (count (nth-value 1
                             (call-with-plpgsql-statement-snapshot
                              (lambda ()
                                (call-with-routine-dml-returning
                                 (scalar-routine-dml-executor statement) statement
                                 :receiver receiver :retained-rows (if variables 1 0)))))))
      (setf *plpgsql-row-count* count)
      (unless variables
        (setf (plpgsql-variable-value *plpgsql-found-variable*) (plusp count))))))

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
                  (make-sql-record :fields fields :values (copy-subquery-value row))))
        (t (funcall *plpgsql-result-receiver* (copy-subquery-value (aref row 0))))))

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
                            (or (simple-routine-expression-p expr t)
                                (and allow-bytea-literal-p (eq (first expr) :const)
                                     (eq (expr-type expr) :bytea))
                                (and (native-plpgsql-setting-call-p expr)
                                     (every (lambda (argument)
                                              (simple-routine-expression-p argument t))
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
  (let* ((prepared (prepare-select (if static-p (own-plpgsql-syntax query) query)))
         (direct-targets (direct-plpgsql-return-query-targets prepared)))
    (if direct-targets
        (deliver-direct-plpgsql-return-query-row direct-targets fields receive-row)
        (let* ((plan (plan-prepared-select prepared))
               (targets (getf (query-plan-prepared plan) :targets)))
          (check-plpgsql-return-query-shape targets fields)
          (call-with-admitted-select-plan
           plan
           (lambda (relations)
             (let* ((root (query-plan-physical plan))
                    (*select-wire-text-demand*
                      ;; A sort may write its own spill before the routine receiver.
                      (when (and *plpgsql-result-wire-text-slots* (eq (first root) :project))
                        (simple-select-wire-text-demand root relations *plpgsql-result-wire-text-slots*))))
               (map-query-plan-rows plan relations receive-row :borrow-row-values-p t))))))))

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

(defun record-plpgsql-row-count (count)
  "Publish the statement's processed count and FOUND together."
  (setf *plpgsql-row-count* count
        (plpgsql-variable-value *plpgsql-found-variable*) (plusp count)))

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
     (make-sql-record :fields fields :values (copy-subquery-value (sql-record-values value))))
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
                     (copy-subquery-value
                      (plpgsql-cast-value value source (pg-routine-result-type *plpgsql-routine*) -1)))))))

(defun reject-plpgsql-procedure-return-value (routine)
  "Match make_return_stmt's distinction between void and OUT procedures."
  (if (pg-routine-declared-outputs-p routine)
      (ereport "42804" "RETURN cannot have a parameter in function with OUT parameters")
      (ereport "42601" "RETURN cannot have a parameter in a procedure")))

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
                     (copy-subquery-value value)
                     (ereport "42804" "cannot return non-composite value from function returning composite type"))
                 (plpgsql-cast-value (copy-subquery-value value) source target -1))))))
      (expression (ereport "42804" "RETURN cannot have a parameter in a DO block"))
      (t (throw *plpgsql-return-tag* nil)))))

(defvar *plpgsql-exception* nil)

(defun call-with-plpgsql-subtransaction (function)
  "Run a block under the heap and resource checkpoints used by SAVEPOINT."
  (declare (dynamic-extent function)
           (inline make-backend-savepoint))
  (let* ((backend *backend*)
         (outer (backend-savepoints backend))
         (checkpoint (make-backend-savepoint))
         (stack (cons checkpoint outer)))
    ;; Populate the empty checkpoint after declaring its lifetime so that
    ;; the captured values retain their own lifetimes when restored.
    (declare (dynamic-extent checkpoint stack))
    (capture-backend-savepoint backend nil checkpoint)
    (let ((*plpgsql-subtransaction-depth* (1+ *plpgsql-subtransaction-depth*)))
      ;; Link and unlink under the mask, while allowing interrupts in the block.
      (sb-sys:without-interrupts
        (unwind-protect
             (progn
               (setf (backend-savepoints backend) stack)
               (sb-sys:with-local-interrupts
                 (handler-case (progn (funcall function) nil)
                   (error (condition)
                     (when (or (fatal-error-p condition)
                               (not (member checkpoint (backend-savepoints backend))))
                       (error condition))
                     (rollback-backend-savepoint backend checkpoint)
                     condition))))
          (when (member checkpoint (backend-savepoints backend))
            (setf (backend-savepoints backend) outer)
            (unless outer (setf (backend-heap-undo-log backend) nil))))))))

(defun plpgsql-exception-matches-p (state condition)
  (if (eq condition :others)
      (not (member state '("57014" "P0004") :test #'equal))
      (or (string= state condition)
          (and (string= condition "000" :start1 2)
               (string= state condition :end1 2 :end2 2)))))

(defun execute-plpgsql-exception-handler (stream condition handlers qualifier)
  (unless (typep condition 'pg-error) (error condition))
  (let* ((state (pg-error-sqlstate condition))
         (handler (find-if (lambda (entry)
                             (some (lambda (name) (plpgsql-exception-matches-p state name))
                                   (first entry)))
                           handlers)))
    (unless handler (error condition))
    (let ((*plpgsql-exception* condition)
          (*plpgsql-variables*
            (list* (make-plpgsql-variable :name "sqlstate" :qualifier qualifier :type :text :typmod -1
                                          :value state :constant-p t)
                   (make-plpgsql-variable :name "sqlerrm" :qualifier qualifier :type :text :typmod -1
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
            (when condition (execute-plpgsql-exception-handler stream condition handlers (getf ast :label))))
          (body)))))

(defun execute-plpgsql-current-diagnostics (assignments)
  (loop for (name item) in assignments
        for variable = (plpgsql-target-variable name)
        do (cond ((string= item "row_count")
                  (assign-plpgsql-variable variable *plpgsql-row-count* :int8))
                 ((string= item "pg_routine_oid")
                  (assign-plpgsql-variable variable
                                           (if *plpgsql-routine* (pg-routine-oid *plpgsql-routine*) 0)
                                           :oid))
                 (t (ereport "0A000" "unsupported diagnostics item ~a" item)))))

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

(defvar *plpgsql-control-labels* nil
  "Lexically enclosing labeled loop and block targets for the current invocation.")

(defun extend-plpgsql-control-labels (name tag)
  (if name (acons name tag *plpgsql-control-labels*) *plpgsql-control-labels*))

(defun execute-plpgsql-scoped-block (stream ast)
  (with-plpgsql-variable-pool-scope
    (let ((*plpgsql-variables* *plpgsql-variables*)
          (label (getf ast :label)))
      (initialize-plpgsql-block-variables (getf ast :declarations) label)
      (if label
          (let* ((tag (cons nil nil))
                 (*plpgsql-control-labels* (extend-plpgsql-control-labels label tag)))
            (catch tag (execute-plpgsql-block-body stream ast)))
          (execute-plpgsql-block-body stream ast)))))

(defmacro with-plpgsql-loop-context ((label) &body body)
  "Give loop control a fresh target and keep cached expressions in their lexical scope."
  `(let ((*plpgsql-loop-tag* (cons nil nil))
         (*plpgsql-loop-expressions*
           (or (current-plpgsql-loop-expression-cache)
               (make-plpgsql-loop-expression-cache :variables *plpgsql-variables*))))
     (let ((*plpgsql-control-labels* (extend-plpgsql-control-labels ,label *plpgsql-loop-tag*)))
       ,@body)))

(defun plpgsql-direct-variable-source (syntax)
  "Resolve an unqualified variable reference without constructing an expression plan."
  (when (and *plpgsql-execution-p* (eq (first syntax) :column)
             (stringp (second syntax)) (null (cddr syntax)))
    (find-plpgsql-variable (second syntax))))

(defun execute-plpgsql-loop-body (stream statements assignments)
  "Reuse local source bindings and integer evaluators after the first assignment."
  (check-for-interrupts)
  (catch *plpgsql-loop-tag*
    (loop for statement in statements for slot from 0
          do (let ((entry (and assignments (svref assignments slot))))
               (when (and assignments (null entry) (eq (getf statement :type) :do-assign))
                 (check-for-interrupts)
                 (let* ((variable (plpgsql-target-variable (getf statement :name)))
                        (syntax (getf statement :expression))
                        (source (or (plpgsql-direct-variable-source syntax)
                                    (prepare-plpgsql-integer-expression syntax nil))))
                   (setf entry (if source (cons variable source) :generic)
                         (svref assignments slot) entry)))
               (if (consp entry)
                   (progn
                     (check-for-interrupts)
                     (let ((source (cdr entry)))
                       (multiple-value-bind (value type)
                           (if (plpgsql-variable-p source)
                               (values (plpgsql-variable-value source) (plpgsql-variable-type source))
                               (funcall source))
                         (assign-plpgsql-variable (car entry) value type))))
                   (execute-do-statement stream statement))))))

(defun plpgsql-integer-for-bound (expression description)
  (multiple-value-bind (value type) (eval-plpgsql-expression expression)
    (let ((bound (plpgsql-cast-value value type :int4 -1)))
      (when (eq bound +null+)
        (ereport "22004" "~a of FOR loop cannot be null" description))
      bound)))

(defun plpgsql-direct-for-assignment-source (statements)
  "Resolve the source of a sole direct variable assignment in a stored FOR loop."
  (when (and *plpgsql-routine* (consp statements) (null (rest statements)))
    (let ((statement (first statements)))
      (when (eq (getf statement :type) :do-assign)
        (plpgsql-direct-variable-source (getf statement :expression))))))

(defun execute-plpgsql-integer-for (stream ast)
  "Evaluate bounds once in the enclosing scope, then bind the private integer variable."
  (let* ((start (plpgsql-integer-for-bound (getf ast :start) "lower bound"))
         (end (plpgsql-integer-for-bound (getf ast :end) "upper bound"))
         (step-expression (getf ast :step))
         (step (if step-expression (plpgsql-integer-for-bound step-expression "BY value") 1))
         (reverse-p (getf ast :reverse))
         (delta (if reverse-p (- step) step))
         (label (getf ast :label))
         (variable (make-plpgsql-variable :name (getf ast :name) :qualifier label
                                          :type :int4 :typmod -1))
         (*plpgsql-variables* (cons variable *plpgsql-variables*))
         (statements (getf ast :statements))
         (found nil))
    (unless (plusp step)
      (ereport "22023" "BY value of FOR loop must be greater than zero"))
    (macrolet ((for-values (increment &body actions)
                 `(with-plpgsql-loop-context (label)
                    ;; Both bounds fit int4. A step past its limits passes the ending bound.
                    (loop for value = start then (+ value ,increment)
                          while (if reverse-p (>= value end) (<= value end))
                          do (setf found t (plpgsql-variable-value variable) value)
                          ,@actions))))
      (flet ((run-loop (assignments)
               (for-values delta when (eq :do-exit (execute-plpgsql-loop-body stream statements assignments))
                           do (return))))
        (let ((source (and (if reverse-p (>= start end) (<= start end))
                           (plpgsql-direct-for-assignment-source statements))))
          (cond (source
                 (check-for-interrupts)
                 (let ((target (plpgsql-target-variable (getf (first statements) :name)))
                       (source-type (plpgsql-variable-type source)))
                   (for-values delta do (check-for-interrupts)
                               (assign-plpgsql-variable target (plpgsql-variable-value source) source-type))))
                ((null *plpgsql-routine*) (run-loop nil))
                (t
                 (let ((count (length statements)))
                   (if (<= count 32)
                       (let ((assignments (make-array count :initial-element nil)))
                         ;; The cache holds bindings for this loop entry. Only the
                         ;; loop body receives it and no plan retains the vector.
                         (declare (dynamic-extent assignments))
                         (run-loop assignments))
                       (run-loop (make-array count :initial-element nil)))))))))
    (setf (plpgsql-variable-value *plpgsql-found-variable*) found)))

(defun execute-do-statement (stream ast)
  "Execute a PL/pgSQL statement in the surrounding transaction."
  (check-for-interrupts)
  (case (getf ast :type)
    (:do-null (values))
    (:do-block (execute-plpgsql-scoped-block stream ast))
    (:do-if
        (dolist (statement (getf ast (if (true-p (eval-plpgsql-expression (getf ast :condition) t))
                                         :then :else)))
          (execute-do-statement stream statement)))
    (:do-loop
        (let* ((condition (getf ast :condition))
               (statements (getf ast :statements))
               (assignments (when *plpgsql-routine* (make-array (length statements) :initial-element nil))))
          (with-plpgsql-loop-context ((getf ast :label))
            (loop while (or (null condition) (true-p (eval-plpgsql-expression condition t)))
                  when (eq :do-exit (execute-plpgsql-loop-body stream statements assignments))
                    do (return)))))
    (:do-integer-for (execute-plpgsql-integer-for stream ast))
    ((:do-exit :do-continue)
     (let* ((label (getf ast :label))
            (tag (if label (cdr (assoc label *plpgsql-control-labels* :test #'equal))
                     *plpgsql-loop-tag*)))
       (unless tag (validate-plpgsql-exit-target ast nil))
       (when (or (null (getf ast :condition))
                 (true-p (eval-plpgsql-expression (getf ast :condition) t)))
         (throw tag (getf ast :type)))))
    (:do-assign
        (let ((variable (plpgsql-target-variable (getf ast :name))))
          (multiple-value-bind (value type) (eval-plpgsql-expression (getf ast :expression))
            (assign-plpgsql-variable variable value type))))
    (:do-dml (execute-plpgsql-dml ast))
    (:do-return (execute-plpgsql-return ast))
    (:do-return-next (execute-plpgsql-return-next ast))
    (:do-raise (execute-plpgsql-raise ast))
    (:do-reraise
        (if *plpgsql-exception*
            (error *plpgsql-exception*)
            (ereport "0Z002" "RAISE without parameters cannot be used outside an exception handler")))
    (:do-current-diagnostics (execute-plpgsql-current-diagnostics (getf ast :assignments)))
    (:do-stacked-diagnostics (execute-plpgsql-stacked-diagnostics (getf ast :assignments)))
    ((:do-commit :do-rollback) (execute-plpgsql-transaction-end ast))
    (:do-set-transaction
        ;; Acquiring a snapshot here would forbid changing isolation in a new segment.
        (check-procedural-utility-volatility *plpgsql-routine* "SET")
      (exec-set-transaction (getf ast :transaction-options)))
    (:do-return-query
        ;; SHOW reads live settings without acquiring a database snapshot.
        (let ((query (getf ast :query)))
          (if (eq (getf query :type) :show)
              (execute-plpgsql-return-query ast)
              (let ((show (unless query (cached-plpgsql-literal-return-show ast))))
                (if show
                    ;; A bare query literal and no USING leave no inputs to evaluate.
                    (let ((*subquery-execution-active-p* nil))
                      (with-plpgsql-execute-context (#() #())
                        (record-plpgsql-row-count (append-plpgsql-return-query-rows show))))
                    (call-with-plpgsql-statement-snapshot
                     (lambda () (execute-plpgsql-return-query ast))))))))
    (otherwise
     (call-with-plpgsql-statement-snapshot
      (lambda ()
        (unless (eq (getf ast :type) :do-execute)
          (recovery-check-statement (or (getf ast :query) ast)))
        (case (getf ast :type)
          (:perform
           (record-plpgsql-row-count (nth-value 1 (exec-perform (own-plpgsql-syntax (getf ast :query))))))
          (:do-select-into (execute-plpgsql-select-into ast))
          (:do-execute (execute-plpgsql-dynamic-sql ast))
          (:call (invoke-call-statement (own-plpgsql-syntax ast) *plpgsql-routine* :static))
          (:do (execute-inline-plpgsql stream ast))
          (otherwise
           (when (or *plpgsql-routine* (plusp *plpgsql-subtransaction-depth*))
             (ereport "0A000" "utility commands are not supported in this PL/pgSQL context"))
           (case (getf ast :type)
             ((:create-role :alter-role :grant-role-function) (exec-role-change stream ast))
             (:set (exec-set stream ast))
             (:reset (exec-reset stream ast))
             (t (ereport "0A000" "unsupported PL/pgSQL statement"))))))))))

(defun validate-plpgsql-exit-target (ast controls)
  (let ((label (getf ast :label))
        (exit-p (eq (getf ast :type) :do-exit)))
    (if label
        (let ((target (assoc label controls :test #'equal)))
          (unless target
            (ereport "42601" "there is no label ~s attached to any block or loop enclosing this statement" label))
          (when (and (not exit-p) (eq (cdr target) :block))
            (ereport "42601" "block label ~s cannot be used in CONTINUE" label)))
        (unless (rassoc :loop controls)
          (ereport "42601" (if exit-p "EXIT cannot be used outside a loop, unless it has a label"
                               "CONTINUE cannot be used outside a loop"))))))

(defun plpgsql-invocation-label (routine)
  (if routine (pg-routine-name routine) "inline_code_block"))

(defun validate-plpgsql-block (block routine)
  "Resolve procedural targets without evaluating expressions or executing SQL."
  (labels ((bind-target (name qualifier constant-p scope)
             (let ((scope (acons name constant-p scope)))
               (if qualifier (acons (cons qualifier name) constant-p scope) scope)))
           (bind-parameter (name position qualifier scope)
             (let ((positional-name (plpgsql-positional-name position)))
               (dolist (alias (if name (list positional-name name) (list positional-name)) scope)
                 (when (assoc alias scope :test #'equal)
                   (ereport "42P13" "parameter name \"~a\" used more than once" alias))
                 (setf scope (bind-target alias qualifier nil scope)))))
           (require-target (name scope)
             (let ((binding (assoc name scope :test #'equal)))
               (unless binding (ereport "42601" "\"~a\" is not a known variable" (plpgsql-target-name name)))
               (when (cdr binding)
                 (ereport "22005" "variable \"~a\" is declared CONSTANT" (plpgsql-target-name name)))))
           (visit-list (statements scope controls)
             (dolist (statement statements) (visit statement scope controls)))
           (visit (ast scope controls)
             (case (getf ast :type)
               (:do-block
                   (let ((locals nil)
                         (label (getf ast :label)))
                     (dolist (declaration (getf ast :declarations))
                       (when (named-row-syntax-p (second declaration)) (resolve-named-row-type (second declaration)))
                       (let ((name (first declaration)))
                         (when (assoc name locals :test #'equal)
                           (ereport "42601" "duplicate declaration of variable \"~a\"" name))
                         (push (cons name (sixth declaration)) locals)))
                     (let ((nested (reduce (lambda (bindings local)
                                             (bind-target (car local) label (cdr local) bindings))
                                           locals :initial-value scope))
                           (controls (if label (acons label :block controls) controls)))
                       (visit-list (getf ast :statements) nested controls)
                       (dolist (handler (getf ast :handlers))
                         (visit-list (second handler)
                                     (bind-target "sqlstate" label t
                                                  (bind-target "sqlerrm" label t nested))
                                     controls)))))
               (:do-if
                   (visit-list (getf ast :then) scope controls)
                 (visit-list (getf ast :else) scope controls))
               ((:do-loop :do-integer-for)
                (visit-list (getf ast :statements)
                            (if (eq (getf ast :type) :do-integer-for)
                                (bind-target (getf ast :name) (getf ast :label) nil scope)
                                scope)
                            (acons (getf ast :label) :loop controls)))
               ((:do-exit :do-continue) (validate-plpgsql-exit-target ast controls))
               (:do-assign (require-target (getf ast :name) scope))
               ((:do-select-into :do-execute :do-dml)
                (dolist (name (getf ast :names)) (require-target name scope)))
               ((:do-current-diagnostics :do-stacked-diagnostics)
                (dolist (assignment (getf ast :assignments))
                  (require-target (first assignment) scope)))
               (:do-return-next
                   (unless (and routine (pg-routine-returns-set-p routine))
                     (ereport "42804" "cannot use RETURN NEXT in a non-SETOF function"))
                 (if (pg-routine-result-fields routine)
                     (when (getf ast :expression)
                       (ereport "42804" "RETURN NEXT cannot have a parameter in function with OUT parameters"))
                     (unless (getf ast :expression)
                       (ereport "42601" "missing expression at or near \";\""))))
               (:do-return-query
                   (unless (and routine (pg-routine-returns-set-p routine))
                     (ereport "42804" "cannot use RETURN QUERY in a non-SETOF function")))
               (:do-return
                   (cond ((and routine (pg-routine-procedure-p routine))
                          (when (getf ast :expression)
                            (reject-plpgsql-procedure-return-value routine)))
                         ((and routine (pg-routine-returns-set-p routine))
                          (when (getf ast :expression)
                            (ereport "42804" "RETURN cannot have a parameter in function returning set")))
                         ((and routine (pg-routine-declared-outputs-p routine))
                          (when (getf ast :expression)
                            (ereport "42804" "RETURN cannot have a parameter in function with OUT parameters")))
                         ((and routine (null (getf ast :expression)))
                          (ereport "42601" "RETURN must specify a value"))
                         ((and (null routine) (getf ast :expression))
                          (ereport "42804" "RETURN cannot have a parameter in a DO block")))))))
    (let ((qualifier (plpgsql-invocation-label routine))
          (scope nil))
      (when routine
        (if (pg-routine-declared-outputs-p routine)
            (loop for (name) in (procedure-parameter-declarations routine) for position from 1
                  do (setf scope (bind-parameter name position qualifier scope)))
            (progn
              (loop for name in (pg-routine-argument-names routine) for position from 1
                    do (setf scope (bind-parameter name position qualifier scope)))
              (loop for (name) in (pg-routine-result-fields routine)
                    for position from (1+ (length (pg-routine-argument-types routine)))
                    do (setf scope (bind-parameter name position qualifier scope))))))
      (visit block (bind-target "found" qualifier nil scope)
             (list (cons qualifier :block)))))
  block)

(defun plpgsql-procedure-variables (routine qualifier arguments)
  "Build declaration-order locals and collect the same cells for OUT and INOUT fields."
  (let ((locals nil) (outputs nil) (slot 0))
    (loop for (name type mode) in (procedure-parameter-declarations routine)
          for position from 1
          for input-slot = (unless (eq mode :out) (prog1 slot (incf slot)))
          for variable = (make-plpgsql-variable
                          :name name :qualifier qualifier :type type :typmod -1
                          :argument-slot input-slot :positional-name (plpgsql-positional-name position)
                          :value (if input-slot (svref arguments input-slot) +null+))
          do (push variable locals)
             (when (member mode '(:out :inout)) (push variable outputs)))
    (cons (nreverse outputs) (nreverse locals))))

(declaim (inline plpgsql-invocation-vector))
(defun plpgsql-invocation-vector (items)
  "Convert invocation arguments or types to a vector, with a fast path for singleton lists."
  (if (and (consp items) (null (cdr items)))
      (vector (car items))
      (coerce items 'vector)))

(defun run-plpgsql-block (stream block &optional routine arguments input-collation receive expected-record-fields borrow-result-rows-p result-wire-text-slots)
  "Execute a validated block with a fresh procedural frame."
  (with-plpgsql-variable-pool-scope
    (let* ((qualifier (plpgsql-invocation-label routine))
           (exit-tag (cons nil nil))
           (*plpgsql-routine* routine)
           (*plpgsql-row-count* 0)
           (*plpgsql-result-receiver* receive)
           (*plpgsql-result-receiver-borrows-rows-p* borrow-result-rows-p)
           (*plpgsql-result-wire-text-slots* result-wire-text-slots)
           (*plpgsql-expected-record-fields* expected-record-fields)
           (*plpgsql-execution-p* t)
           (*statement-nested-p* t)
           (*plpgsql-found-variable*
             (borrow-plpgsql-variable :name "found" :qualifier qualifier
                                      :type :bool :typmod -1 :value nil))
           (*plpgsql-exception* nil)
           (*plpgsql-loop-tag* nil)
           (*plpgsql-control-labels* (list (cons qualifier exit-tag)))
           (*plpgsql-loop-expressions* nil)
           (*plpgsql-execute-cache* :pending)
           ;; CATCH needs distinct object identity for each invocation.
           (*plpgsql-return-tag* (cons nil nil))
           (*sql-routine-parse-context* routine)
           (*sql-routine-input-collation* input-collation)
           (*query-parameter-types*
             (when routine (plpgsql-invocation-vector (pg-routine-argument-types routine))))
           (*plpgsql-argument-values* (when routine (plpgsql-invocation-vector arguments)))
           (*query-parameter-values* *plpgsql-argument-values*)
           (procedure-variables
             (when (and routine (pg-routine-declared-outputs-p routine))
               (plpgsql-procedure-variables routine qualifier *plpgsql-argument-values*)))
           (*plpgsql-result-variables*
             (if procedure-variables
                 (car procedure-variables)
                 (when routine
                   (loop for (name type) in (pg-routine-result-fields routine)
                         for position from (1+ (length (pg-routine-argument-types routine)))
                         collect (borrow-plpgsql-variable :name name :qualifier qualifier
                                                          :type type :typmod -1 :value +null+
                                                          :positional-name (plpgsql-positional-name position))))))
           (*plpgsql-variables*
             (cons *plpgsql-found-variable*
                   (if procedure-variables
                       (cdr procedure-variables)
                       (append *plpgsql-result-variables*
                               (when routine
                                 (loop for name in (pg-routine-argument-names routine)
                                       for type in (pg-routine-argument-types routine)
                                       for slot from 0
                                       collect (borrow-plpgsql-variable :name name :qualifier qualifier
                                                                        :type type :typmod -1
                                                                        :argument-slot slot
                                                                        :positional-name (plpgsql-positional-name (1+ slot))
                                                                        :value (svref *plpgsql-argument-values* slot)))))))))

      (let ((result (catch *plpgsql-return-tag*
                      (let ((completed (catch exit-tag
                                         (execute-do-statement stream block)
                                         t)))
                        (when (or (and routine (not procedure-variables)
                                       (not (pg-routine-procedure-p routine)) (not receive))
                                  (eq completed :do-exit))
                          (ereport "2F005" "control reached end of function without RETURN"))))))
        (if (and procedure-variables (not receive))
            (if (or (pg-routine-procedure-p routine) (eq (pg-routine-result-type routine) :record))
                (make-sql-record :fields (pg-routine-result-fields routine)
                                 :values (map 'vector
                                              (lambda (variable)
                                                (copy-subquery-value (plpgsql-variable-value variable)))
                                              *plpgsql-result-variables*))
                (copy-subquery-value (plpgsql-variable-value (first *plpgsql-result-variables*))))
            result)))))

(defun execute-inline-plpgsql (stream ast &optional atomic-p)
  "Execute an anonymous block and leave completion to its caller."
  (check-procedural-utility-volatility *plpgsql-routine* "DO")
  (let ((block (do-statement-block ast))
        (*nonatomic-plpgsql-p*
          (and *nonatomic-plpgsql-p* (not atomic-p) (zerop *plpgsql-subtransaction-depth*)))
        (*executing-do-p* t)
        (*defer-command-complete-p* t)
        (*deferred-command-completes* nil))
    (session-remember-settings)
    (run-plpgsql-block stream (validate-plpgsql-block block nil))))

(defun exec-do (stream ast)
  (execute-inline-plpgsql stream ast)
  (send-command-complete stream "DO"))
