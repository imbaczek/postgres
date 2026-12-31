;;;; Prepare and execute PL/pgSQL SQL statements and bind their outputs.

(in-package #:pg)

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

(defvar *nonatomic-plpgsql-p* nil
  "Whether the current procedural invocation can start a new transaction.")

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

(defun record-plpgsql-row-count (count)
  "Publish the statement's processed count and FOUND together."
  (setf *plpgsql-row-count* count
        (plpgsql-variable-value *plpgsql-found-variable*) (plusp count)))
