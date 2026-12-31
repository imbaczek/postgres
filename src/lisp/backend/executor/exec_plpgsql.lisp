;;;; Run PL/pgSQL blocks, control flow, exceptions and nested statements.

(in-package #:pg)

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
                     (when (fatal-error-p condition)
                       (when (member checkpoint (backend-savepoints backend))
                         (abort-savepoint-attempts backend checkpoint))
                       (error condition))
                     (unless (member checkpoint (backend-savepoints backend))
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

(defvar *plpgsql-loop-tag* nil
  "Each loop pushes its kind onto this list and catches its own cons.
A labeled block uses (:BLOCK . enclosing-loop-tag) without pushing.
Only a labeled transfer needs to inspect the enclosing loops.")

(defun plpgsql-transfer-leaves-for-p (target)
  "Check the loops a labeled jump would bypass in exec_stmt_fori.
A block sits inside its enclosing loop. A loop target runs its own
epilogue on EXIT and stays in the body on CONTINUE. Neither counts
as a skipped FOR."
  (loop with stop = (if (eq (car target) :block) (cdr target) target)
        for tag on *plpgsql-loop-tag*
        until (eq tag stop)
          thereis (eq (car tag) :integer-for)))

(declaim (inline execute-plpgsql-loop-control))

(defun execute-plpgsql-loop-control (ast)
  "Propagate EXIT or CONTINUE, publishing FOUND for skipped integer FOR epilogues.
A local CONTINUE stays inside its loop. Errors during the condition or
body bypass this transfer and leave FOUND at the last completed statement."
  (let* ((label (getf ast :label))
         (tag (if label (cdr (assoc label *plpgsql-control-labels* :test #'equal))
                  *plpgsql-loop-tag*)))
    (unless tag (validate-plpgsql-exit-target ast nil))
    (when (or (null (getf ast :condition))
              (true-p (eval-plpgsql-expression (getf ast :condition) t)))
      (when (and label (plpgsql-transfer-leaves-for-p tag))
        (setf (plpgsql-variable-value *plpgsql-found-variable*) t))
      (throw tag (getf ast :type)))))

(defun extend-plpgsql-control-labels (name tag)
  (if name (acons name tag *plpgsql-control-labels*) *plpgsql-control-labels*))

(defun execute-plpgsql-scoped-block (stream ast)
  (with-plpgsql-variable-pool-scope
    (let ((*plpgsql-variables* *plpgsql-variables*)
          (label (getf ast :label)))
      (initialize-plpgsql-block-variables (getf ast :declarations) label)
      (if label
          (let* ((tag (cons :block *plpgsql-loop-tag*))
                 (*plpgsql-control-labels* (extend-plpgsql-control-labels label tag)))
            (catch tag (execute-plpgsql-block-body stream ast)))
          (execute-plpgsql-block-body stream ast)))))

(defmacro with-plpgsql-loop-context ((label &key integer-for) &body body)
  "Give loop control a fresh target and keep cached expressions in their lexical scope."
  `(let ((*plpgsql-loop-tag* (cons ,(if integer-for :integer-for :loop) *plpgsql-loop-tag*))
         (*plpgsql-loop-expressions*
           (or (current-plpgsql-loop-expression-cache)
               (make-plpgsql-loop-expression-cache :variables *plpgsql-variables*))))
     (let ((*plpgsql-control-labels* (extend-plpgsql-control-labels ,label *plpgsql-loop-tag*)))
       ,@body)))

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
    (let ((bound (if (plpgsql-integer-fits-p value type :int4)
                     value
                     (plpgsql-cast-value value type :int4 -1))))
      (when (eq bound +null+)
        (ereport "22004" "~a of FOR loop cannot be null" description))
      bound)))

(defun plpgsql-direct-for-assignment-source (statements)
  "Resolve the source of a sole direct variable assignment in a stored FOR loop."
  (when (and *plpgsql-routine* (consp statements) (null (rest statements)))
    (let ((statement (first statements)))
      (when (eq (getf statement :type) :do-assign)
        (plpgsql-direct-variable-source (getf statement :expression))))))

(declaim (inline call-with-plpgsql-loop-assignments))

(defun call-with-plpgsql-loop-assignments (statements function)
  "Keep cached bindings private to this entry into a stored loop.
The loop body alone sees the vector. Bound stack use for long loop bodies
and leave anonymous blocks on the uncached path."
  (declare (dynamic-extent function))
  (if *plpgsql-routine*
      (let ((count (length statements)))
        (if (<= count 32)
            (let ((assignments (make-array count :initial-element nil)))
              (declare (dynamic-extent assignments))
              (funcall function assignments))
            (funcall function (make-array count :initial-element nil))))
      (funcall function nil)))

(declaim (inline run-plpgsql-integer-range))

(defun run-plpgsql-integer-range (variable start end delta body)
  "Run BODY for each inclusive int4 value until it requests EXIT.
The signed step is nonzero. One extra bit holds the first out-of-range
value, which fails the bound check before it reaches the loop variable."
  (declare (type plpgsql-variable variable)
           (type (signed-byte 32) start end delta)
           (type function body)
           (dynamic-extent body))
  (loop for i of-type (signed-byte 33) = start then (+ i delta)
        while (if (minusp delta) (>= i end) (<= i end))
        do (setf (plpgsql-variable-value variable) i)
           (when (eq (funcall body) :do-exit) (return))))

(defun execute-plpgsql-for-assignment (variable start end delta statement source)
  "Resolve a stored loop's sole simple assignment once, after entering the loop."
  (check-for-interrupts)
  (let ((target (plpgsql-target-variable (getf statement :name)))
        (source-type (plpgsql-variable-type source)))
    (run-plpgsql-integer-range
     variable start end delta
     (lambda ()
       (check-for-interrupts)
       (assign-plpgsql-variable target (plpgsql-variable-value source) source-type)
       nil))))

(defun execute-plpgsql-integer-for (stream ast)
  "Evaluate bounds in the enclosing scope and publish FOUND when the loop finishes."
  (let* ((start (plpgsql-integer-for-bound (getf ast :start) "lower bound"))
         (end (plpgsql-integer-for-bound (getf ast :end) "upper bound"))
         (step-expression (getf ast :step))
         (step (if step-expression (plpgsql-integer-for-bound step-expression "BY value") 1))
         (reverse-p (getf ast :reverse))
         (entered-p (if reverse-p (>= start end) (<= start end))))
    (unless (plusp step)
      (ereport "22023" "BY value of FOR loop must be greater than zero"))
    (when entered-p
      (with-plpgsql-variable-pool-scope
        (let* ((delta (if reverse-p (- step) step))
               (label (getf ast :label))
               (variable (borrow-plpgsql-variable :name (getf ast :name) :qualifier label
                                                  :type :int4 :typmod -1))
               (*plpgsql-variables* (cons variable *plpgsql-variables*))
               (statements (getf ast :statements))
               (source (plpgsql-direct-for-assignment-source statements)))
          (with-plpgsql-loop-context (label :integer-for t)
            (if source
                (execute-plpgsql-for-assignment variable start end delta (first statements) source)
                (call-with-plpgsql-loop-assignments
                 statements
                 (lambda (assignments)
                   (run-plpgsql-integer-range
                    variable start end delta
                    (lambda () (execute-plpgsql-loop-body stream statements assignments))))))))))
    (setf (plpgsql-variable-value *plpgsql-found-variable*) entered-p)))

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
        (let ((condition (getf ast :condition))
              (statements (getf ast :statements)))
          (with-plpgsql-loop-context ((getf ast :label))
            (call-with-plpgsql-loop-assignments
             statements
             (lambda (assignments)
               (loop while (or (null condition) (true-p (eval-plpgsql-expression condition t)))
                     when (eq :do-exit (execute-plpgsql-loop-body stream statements assignments))
                       do (return)))))))
    (:do-integer-for (execute-plpgsql-integer-for stream ast))
    ((:do-exit :do-continue) (execute-plpgsql-loop-control ast))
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
           (exit-tag (list :block))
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
                                                (copy-query-datum (plpgsql-variable-value variable)))
                                              *plpgsql-result-variables*))
                (copy-query-datum (plpgsql-variable-value (first *plpgsql-result-variables*))))
            result)))))

(defun do-statement-block (ast)
  "Validate DO options and compile the supported PL/pgSQL source."
  (let ((source nil) (source-p nil) (language nil) (language-p nil))
    (dolist (option (getf ast :options))
      (ecase (car option)
        (:source
         (when source-p (ereport "42601" "conflicting or redundant options"))
         (setf source (cdr option) source-p t))
        (:language
         (when language-p (ereport "42601" "conflicting or redundant options"))
         (setf language (cdr option) language-p t))))
    (unless source-p (ereport "42601" "no inline code specified"))
    (unless (or (not language-p) (string= language "plpgsql"))
      (if (member language '("sql" "c" "internal") :test #'string=)
          (ereport "0A000" "language ~a does not support inline code execution" language)
          (ereport "42704" "language ~a does not exist" language)))
    (check-language-usage :plpgsql)
    (compile-do-source source)))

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
