;;;; Scalar and set-returning execution for SQL and PL/pgSQL routines.

(in-package #:pg)

(defun evaluate-scalar-routine-select (statement result-type)
  "Read the first result row and close the plan, including on an early return."
  (with-admitted-routine-select (plan targets relations) (plan-select-query statement)
    (let ((source-type (scalar-routine-source-type targets result-type)))
      (map-query-plan-rows
       plan relations
       (lambda (row)
         (return-from evaluate-scalar-routine-select
           (sql-cast-value (copy-query-datum (aref (car row) 0))
                           source-type result-type -1)))))
    +null+))

(defun execute-scalar-routine-dml (executor statement result-type)
  "Coerce every returned row, retaining the first value as the scalar result."
  (let ((result +null+)
        (source-type nil))
    (call-with-routine-dml-returning
     executor statement
     :receiver
     (lambda (spool targets tag count)
       (declare (ignore spool tag count))
       (when (and result-type (not source-type))
         (scalar-routine-source-type targets result-type)))
     :projector
     (when result-type
       (lambda (row targets)
         (let* ((first-p (null source-type))
                (source (or source-type
                            (setf source-type (scalar-routine-source-type targets result-type))))
                (value (sql-cast-value (copy-query-datum (aref row 0)) source result-type -1)))
           (when first-p (setf result value))
           (vector value)))))
    result))

(defun execute-sql-routine-statement (routine statement result-type)
  (call-with-sql-routine-statement
   routine
   (lambda ()
     (let ((executor (scalar-routine-dml-executor statement)))
       (cond
         ((eq (getf statement :type) :call) (invoke-call-statement statement routine))
         (executor
          (unless (eq (pg-routine-volatility routine) :volatile)
            (ereport "0A000" "~a is not allowed in a non-volatile function" (getf statement :type)))
          (execute-scalar-routine-dml executor statement result-type))
         (result-type (evaluate-scalar-routine-select statement result-type))
         (t (exec-perform statement)))))))

(defun evaluate-scalar-sql-routine (routine arguments input-collation)
  "Execute a scalar SQL function in the caller's statement and transaction."
  (when (and (pg-routine-strict-p routine) (find +null+ arguments))
    (return-from evaluate-scalar-sql-routine +null+))
  (check-sql-routine-call-depth)
  (let ((evaluator (when (and (not (pg-routine-procedure-p routine))
                              (simple-sql-routine-collation-p input-collation))
                     (simple-sql-routine-evaluator routine))))
    (when evaluator
      ;; Reuse the compiled expression, never the result or statement snapshot.
      (let ((inputs (if (listp arguments) arguments (coerce arguments 'list))))
        (return-from evaluate-scalar-sql-routine
          (if (eq (pg-routine-volatility routine) :volatile)
              (progn
                (detach-select-index-scans)
                (call-with-sql-routine-statement
                 routine (lambda ()
                           ;; Preserve the interrupt check at the first iterator pull.
                           (check-for-interrupts)
                           (funcall evaluator inputs))))
              (funcall evaluator inputs))))))
  (with-detached-select-index-scope
    (let* ((*plpgsql-execution-p* nil)
           (*sql-routine-call-depth* (1+ *sql-routine-call-depth*))
           (*sql-routine-parse-context* routine)
           (*sql-routine-input-collation* input-collation)
           (*query-parameter-types* (coerce (pg-routine-argument-types routine) 'vector))
           (*query-parameter-values* (coerce arguments 'vector))
           (*subquery-execution-active-p* nil)
           (statements (parsed-stored-routine-body routine)))
      (loop for (statement . rest) on statements
            for result-type = (unless (or rest (pg-routine-procedure-p routine)) (pg-routine-result-type routine))
            for value = (execute-sql-routine-statement routine statement result-type)
            unless rest return value))))

(defun observe-stored-routine-invocation (routine)
  "Schedule catalog acceptance after an invocation first compiles a stale descriptor.
The current invocation retains the descriptor it already selected. The next
lookup can then observe invalidations that reached the backend in the meantime.
Weak keys allow replaced descriptors to be collected."
  (when (and *backend* (not (eq routine (backend-last-invoked-routine-descriptor *backend*))))
    (setf (backend-last-invoked-routine-descriptor *backend*) routine)
    (let ((invoked (or (backend-invoked-routine-descriptors *backend*)
                       (setf (backend-invoked-routine-descriptors *backend*)
                             (make-hash-table :test #'eq :weakness :key)))))
      (unless (gethash routine invoked)
        (setf (gethash routine invoked) t)
        (when (and *use-portal-routine-catalog*
                   (backend-portal-routine-catalog *backend*)
                   (not (eq (backend-portal-routine-catalog *backend*)
                            (database-routines (current-database)))))
          (setf (backend-portal-routine-accept-pending-p *backend*) t))))))

(defun run-stored-plpgsql-routine (routine arguments input-collation &optional receive expected-record-fields borrow-result-rows-p result-wire-text-slots)
  (check-sql-routine-call-depth)
  (with-detached-select-index-scope
    (let ((*nonatomic-plpgsql-p* (and *nonatomic-plpgsql-p* (pg-routine-procedure-p routine)))
          (*sql-routine-call-depth* (1+ *sql-routine-call-depth*)))
      (run-plpgsql-block nil (select-plpgsql-routine-body routine)
                         routine arguments input-collation receive expected-record-fields borrow-result-rows-p
                         result-wire-text-slots))))

(defun missing-sql-record-result ()
  (ereport "42P13" "return type mismatch in function declared to return record"
           :detail "Function's final statement must be SELECT or INSERT/UPDATE/DELETE/MERGE RETURNING."))

(defun routine-set-source-types (targets routine &optional expected-record-fields)
  (let ((fields (pg-routine-result-fields routine))
        (types (mapcar (lambda (target) (getf target :type)) targets)))
    (cond
      (expected-record-fields
       (let ((message (if (pg-routine-result-row-type-oid routine)
                          (format nil "return type mismatch in function declared to return ~a"
                                  (sql-named-row-type-output (pg-routine-result-row-type-oid routine)))
                          "return type mismatch in function declared to return record")))
         (loop for source in types
               for (nil type) in expected-record-fields
               for position from 1
               unless (sql-assignment-coercion-p source type)
                 do (ereport "42P13" "~a" message
                             :detail (format nil "Final statement returns ~a instead of ~a at column ~d."
                                             (sql-type-display-name source)
                                             (sql-type-display-name type) position)))
         (unless (= (length types) (length expected-record-fields))
           (ereport "42P13" "~a" message
                    :detail (if (> (length types) (length expected-record-fields))
                                "Final statement returns too many columns."
                                "Final statement returns too few columns."))))
       types)
      ((rest fields)
       (unless (and (= (length types) (length fields))
                    (every (lambda (source field) (sql-assignment-coercion-p source (second field)))
                           types fields))
         (ereport "42P13" "return type mismatch in function declared to return a table"))
       types)
      ((eq (pg-routine-result-type routine) :record)
       (unless targets
         (missing-sql-record-result))
       types)
      (t (list (scalar-routine-source-type targets (pg-routine-result-type routine)))))))

(defun coerce-sql-routine-packed-record (value fields)
  "Check a composite result's descriptor without assignment-casting its attributes."
  (cond
    ((null fields) (copy-query-datum value))
    ((eq value +null+)
     (make-sql-record :fields fields :values (make-array (length fields) :initial-element +null+)))
    (t
     (let ((actual (sql-record-fields value))
           (message "function return row and query-specified return row do not match"))
       (unless (= (length actual) (length fields))
         (ereport "42804" "~a" message
                  :detail (format nil "Returned row contains ~d attribute~:p, but query expects ~d."
                                  (length actual) (length fields))))
       ;; The executor matches packed rows by binary type, independently of typmods.
       (loop for (nil source) in actual
             for (nil type) in fields
             for position from 1
             unless (or (eq source type)
                        (loop for (nil from to nil context method) in +sql-builtin-casts+
                                thereis (and (eq source from) (eq type to)
                                             (char= context #\i) (char= method #\b))))
               do (ereport "42804" "~a" message
                           :detail (format nil "Returned type ~a at ordinal position ~d, but query expects ~a."
                                           (sql-type-display-name source)
                                           position (sql-type-display-name type))))
       (make-sql-record :fields fields :values (copy-query-datum (sql-record-values value)))))))

(defun packed-routine-result-p (routine targets)
  "Recognize a single already-composite result before matching individual attributes."
  (and targets (null (rest targets)) (eq (getf (first targets) :type) :record)
       (let ((oid (pg-routine-result-row-type-oid routine)))
         (if oid
             (eql oid (expression-named-row-type-oid (getf (first targets) :expr)))
             (and (eq (pg-routine-result-type routine) :record)
                  (null (pg-routine-result-fields routine)))))))

(defun make-routine-set-projector (targets routine expected-record-fields)
  "Prepare a projector for the final SQL statement's result descriptor."
  (let* ((result-type (pg-routine-result-type routine))
         (declared (pg-routine-result-fields routine)))
    (when (packed-routine-result-p routine targets)
      (return-from make-routine-set-projector
        (lambda (row) (coerce-sql-routine-packed-record (aref row 0) expected-record-fields))))
    (let ((types (routine-set-source-types targets routine expected-record-fields)))
      (if (eq result-type :record)
          (let ((fields (or expected-record-fields declared
                            (mapcar (lambda (target)
                                      (list (getf target :name) (getf target :type) (getf target :typmod)))
                                    targets))))
            (lambda (row)
              (make-sql-record
               :fields fields
               :values (map 'vector
                            (lambda (value source field)
                              (let ((target (second field))
                                    (typmod (or (third field) -1))
                                    (value (copy-query-datum value)))
                                (if (minusp typmod)
                                    (sql-cast-value value source target typmod)
                                    (coerce-dml-assignment-value value source target typmod))))
                            row types fields))))
          (let ((source (first types)))
            (lambda (row) (sql-cast-value (copy-query-datum (aref row 0)) source result-type -1)))))))

(defun prepare-routine-set-query (owner routine statements expected-record-fields)
  "Run preceding statements, then register the final SELECT for resumable pulls."
  (call-with-query-execution-owner
   owner
   (lambda ()
     (loop for (statement . rest) on statements while rest
           do (let ((*subquery-execution-active-p* nil))
                (execute-sql-routine-statement routine statement nil)))
     ;; The owner retains this snapshot across pulls. Prior statements
     ;; have already taken effect and must never be repeated on retry.
     (let ((*fresh-routine-statement-p* nil))
       (with-admitted-routine-select (plan targets relations) (plan-select-query (car (last statements)))
         (when (eq (pg-routine-volatility routine) :volatile)
           (let ((outer-snapshot (backend-snapshot *backend*))
                 (*statement-snapshot-override* nil))
             (unwind-protect
                  (query-execution-owner-acquire-snapshot
                   owner (lambda (registration) (statement-start registration t)))
               (setf (backend-snapshot *backend*) outer-snapshot))))
         (setf (query-execution-owner-binding owner '*subquery-registered-relations*) relations)
         (retain-query-plan-executor-tables plan relations)
         (values plan (make-routine-set-projector targets routine expected-record-fields)
                 (null (query-plan-index-relfilenodes plan relations))))))))

(defun call-with-routine-set-scan (owner plan no-index-leases-p suspendable-p function)
  "Run a scan in its body owner; detach only when returning a suspended row."
  (declare (dynamic-extent function))
  (detach-select-index-scans)
  (call-with-query-execution-owner
   owner
   (lambda ()
     (let ((relations *subquery-registered-relations*)
           (*select-can-suspend-p* (or *select-can-suspend-p* suspendable-p)))
       (call-with-select-index-lease-domain
        (unless no-index-leases-p (query-plan-index-relfilenodes plan relations))
        (lambda ()
          (let ((*iterator-index-scan-domain-p* t)
                (suspended-p nil))
            (unwind-protect
                 (multiple-value-bind (value present) (funcall function relations)
                   (when (and suspendable-p present)
                     (detach-select-index-scans)
                     (setf suspended-p t))
                   (values value present))
              (unless suspended-p
                ;; Close active borrowed scans before unwinding their lease group.
                (sb-sys:without-interrupts
                  (unwind-protect
                       (sb-sys:with-local-interrupts (close-query-execution-owner owner))
                    (setf *select-index-scans*
                          (delete-if #'select-index-scan-borrowed-lease-p
                                     *select-index-scans*)))))))))))))

(defun make-routine-set-row-reader (plan project)
  "Create the one-row reader retained by a target-list routine."
  (let ((iterator nil))
    (lambda (relations)
      (unless iterator
        (setf iterator (make-resumable-query-plan-iterator plan relations :projected-only-p t)))
      (multiple-value-bind (row present) (sql-iterator-next iterator)
        (when present
          (values (funcall project (car row)) t))))))

(defun drain-routine-set (owner plan project no-index-leases-p receive)
  "Finish a FROM routine with one active scan, emitting each detached row immediately."
  (call-with-routine-set-scan
   owner plan no-index-leases-p nil
   (lambda (relations)
     (map-sql-iterator
      (make-resumable-query-plan-iterator plan relations :projected-only-p t)
      (lambda (row)
        (funcall receive (funcall project (car row)))
        nil))))
  ;; The old source iterator retried pending cleanup after EOF. The caller's
  ;; index leases are unrelated to the body once its lease domain has exited.
  (when (eq (query-execution-owner-state owner) :cleanup-pending)
    (let ((*btree-read-leases* nil))
      (close-query-execution-owner owner))))

(defun make-sql-routine-dml-set-iterator (routine statements executor expected-record-fields)
  "Complete mutations eagerly, then drain RETURNING rows from the spillable store."
  (unless (eq (pg-routine-volatility routine) :volatile)
    (ereport "0A000" "write statements are not allowed in a non-volatile function"))
  (loop for (statement . rest) on statements while rest
        do (execute-sql-routine-statement routine statement nil))
  (let ((final (car (last statements)))
        (project nil))
    (when (and (eq (pg-routine-result-type routine) :record)
               (null (pg-routine-result-fields routine)))
      ;; Validate the caller's descriptor before running a mutation. The
      ;; materializer owns and discards partially accumulated rows on error.
      (return-from make-sql-routine-dml-set-iterator
        (materialize-routine-set
         (lambda (receive)
           (call-with-sql-routine-statement
            routine
            (lambda ()
              (call-with-routine-dml-returning
               executor final
               :live-receiver
               (lambda (row targets)
                 (if row
                     (funcall receive (funcall project row))
                     (setf project
                           (make-routine-set-projector targets routine expected-record-fields)))))))))))
    (let ((store nil) (complete nil))
      (unwind-protect
           (progn
             (call-with-sql-routine-statement
              routine
              (lambda ()
                (call-with-routine-dml-returning
                 executor final
                 :receiver
                 (lambda (spool targets tag count)
                   (declare (ignore tag count))
                   (unless project (make-routine-set-projector targets routine nil))
                   (sb-sys:without-interrupts
                     (setf store (adopt-sealed-query-row-spool spool))))
                 :projector
                 (lambda (row targets)
                   (unless project
                     (setf project (make-routine-set-projector targets routine nil)))
                   (vector (funcall project row))))))
             (unless store
               (ereport "42P13" "final statement must return rows"))
             (let ((reader (make-query-replay-reader store)))
               (prog1
                   (make-sql-iterator
                    (lambda ()
                      (multiple-value-bind (row present) (sql-iterator-next reader)
                        (when present
                          (values (aref row 0) t))))
                    (lambda () (close-query-replay-store store)))
                 (setf complete t))))
        (when (and store (not complete)) (close-query-replay-store store))))))

(defun make-stored-routine-set-iterator (routine arguments &optional materialize-p input-collation expected-record-fields record-values-only-p wire-text-slots)
  "Prepare a stored routine for target-list pulls or FROM materialization.
The second value is true when a FROM scan receives fixed row vectors."
  (when (and (pg-routine-strict-p routine) (find +null+ arguments))
    (return-from make-stored-routine-set-iterator
      (make-sql-iterator (lambda () (values nil nil)))))
  (when (and (null expected-record-fields) (pg-routine-result-row-type-oid routine))
    (setf expected-record-fields (routine-result-fields routine)))
  (when (eq (pg-routine-language routine) :plpgsql)
    (when (and (eq (pg-routine-result-type routine) :record)
               (null (pg-routine-result-fields routine))
               (null expected-record-fields))
      (ereport "0A000" "materialize mode required, but it is not allowed in this context"))
    (return-from make-stored-routine-set-iterator
      (let* ((record-fields (when (eq (pg-routine-result-type routine) :record)
                              (or expected-record-fields (pg-routine-result-fields routine))))
             (vectors-p (and record-fields record-values-only-p))
             ;; WITH ORDINALITY adds an outer slot after materialization.
             (result-wire-text-slots (when (and vectors-p wire-text-slots
                                                (= (length wire-text-slots) (length record-fields)))
                                       wire-text-slots)))
        (values (materialize-routine-set
                 (lambda (receive)
                   (run-stored-plpgsql-routine routine arguments input-collation receive
                                               expected-record-fields (not (null record-fields))
                                               result-wire-text-slots))
                 :record-fields record-fields :record-values-only-p vectors-p
                 :wire-text-slots result-wire-text-slots)
                vectors-p))))
  (check-sql-routine-call-depth)
  (let* ((*sql-routine-input-collation* input-collation)
         (statements (parsed-stored-routine-body routine))
         (depth (1+ *sql-routine-call-depth*)))
    (detach-select-index-scans)
    (let* ((final (car (last statements)))
           (executor (scalar-routine-dml-executor final)))
      (when executor
        (unless (getf final :returning)
          (ereport "42P13" "final statement must return rows"))
        (let ((*plpgsql-execution-p* nil)
              (*select-index-scans* nil)
              (*select-index-lease-domain* nil)
              (*select-index-lease-groups* nil)
              (*sql-routine-parse-context* routine)
              (*sql-routine-call-depth* depth)
              (*query-parameter-types* (coerce (pg-routine-argument-types routine) 'vector))
              (*query-parameter-values* (coerce arguments 'vector))
              (*subquery-execution-active-p* nil)
              (*datum-origin-capture* nil))
          (return-from make-stored-routine-set-iterator
            (make-sql-routine-dml-set-iterator routine statements executor expected-record-fields)))))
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
               (multiple-value-bind (plan project no-index-leases-p)
                   (prepare-routine-set-query owner routine statements expected-record-fields)
                 (when materialize-p
                   (return-from make-stored-routine-set-iterator
                     (prog1
                         (materialize-routine-set
                          (lambda (receive)
                            (drain-routine-set owner plan project no-index-leases-p receive)))
                       (setf complete t))))
                 (let ((read-row (make-routine-set-row-reader plan project)))
                   (prog1
                       (make-sql-iterator
                        (lambda ()
                          (let ((*sql-routine-input-collation* input-collation)
                                (*plpgsql-execution-p* nil)
                                (*sql-routine-parse-context* routine)
                                (*sql-routine-call-depth* depth))
                            (call-with-routine-set-scan owner plan no-index-leases-p t read-row)))
                        (lambda ()
                          ;; A suspended body has detached its own scans. The
                          ;; caller can hold unrelated leases when it closes it.
                          (let ((*btree-read-leases* nil))
                            (close-query-execution-owner owner))))
                     (setf complete t))))))
        (when (and owner (not complete))
          (let ((*btree-read-leases* nil))
            (close-query-execution-owner owner)))))))

(defun evaluate-scalar-sql-record-routine (routine arguments input-collation expected-record-fields)
  "Use SQL's result projector, consuming just the first row of a scalar call."
  (let ((iterator (make-stored-routine-set-iterator routine arguments nil input-collation
                                                    expected-record-fields)))
    (unwind-protect
         (multiple-value-bind (row present-p) (sql-iterator-next iterator)
           (if present-p row +null+))
      (close-sql-iterator iterator))))

(defun evaluate-stored-scalar-routine (routine arguments &optional input-collation inlined-p expected-record-fields)
  (unless (or inlined-p (and (pg-routine-strict-p routine) (find +null+ arguments)))
    (observe-stored-routine-invocation routine))
  (ecase (pg-routine-language routine)
    (:sql
     (let ((*nonatomic-plpgsql-p* nil))
       (if (eq (pg-routine-result-type routine) :record)
           (evaluate-scalar-sql-record-routine routine arguments input-collation expected-record-fields)
           (evaluate-scalar-sql-routine routine arguments input-collation))))
    (:plpgsql
     (when (and (pg-routine-strict-p routine) (find +null+ arguments))
       (return-from evaluate-stored-scalar-routine +null+))
     (let ((value (run-stored-plpgsql-routine routine arguments input-collation)))
       (cond ((and (eq value +null+) (pg-routine-result-row-type-oid routine)) +null+)
             (expected-record-fields (normalize-plpgsql-record-result value expected-record-fields))
             ((pg-routine-result-row-type-oid routine)
              (normalize-plpgsql-record-result value (routine-result-fields routine)))
             (t value))))))

(defun invoke-call-statement (ast &optional caller plpgsql-context prepared-call call-parameter-values)
  "Invoke a procedure within the caller's transaction and return its optional result row."
  (unless (eq plpgsql-context :return-query)
    (check-procedural-utility-volatility caller "CALL"))
  (multiple-value-bind (call output-variables bound-p)
      (let ((bound-call (getf ast :bound-call)))
        (cond (bound-call (values bound-call nil t))
              (prepared-call prepared-call)
              (t (prepare-call-statement ast (eq plpgsql-context :static)))))
    (let* ((routine (if bound-p
                        (let ((oid (getf (cdddr call) :routine-oid)))
                          (or (sql-routine-by-oid oid)
                              (ereport "XX000" "cache lookup failed for function ~d" oid)))
                        (lookup-stored-routine-for-call call)))
           (fields (pg-routine-result-fields routine))
           (targets (procedure-result-targets fields)))
      (when (eq plpgsql-context :return-query)
        ;; SPI requires a result descriptor before checking read-only mode.
        (unless fields
          (ereport "42601" "CALL query does not return tuples"))
        (check-procedural-utility-volatility caller "CALL"))
      (when (and fields caller (null plpgsql-context))
        (ereport "0A000" "calling procedures with output arguments is not supported in SQL functions"))
      (when *call-result-column-check*
        (funcall *call-result-column-check* (mapcar #'target->result-column targets)))
      (let* ((*prepared-routine-bindings* nil)
             (*prepared-coercions* nil)
             (*record-prepared-coercions-p* nil)
             (*call-result-column-check* nil)
             (*call-result-format-codes* nil)
             (arguments (let ((*bound-call-operand-p* bound-p)
                              (*query-parameter-values* (or call-parameter-values *query-parameter-values*))
                              (*nonatomic-plpgsql-p* nil))
                          (mapcar (lambda (argument) (eval-expr argument nil)) (third call))))
             (*nonatomic-plpgsql-p*
               (and *nonatomic-plpgsql-p*
                    (or (eq plpgsql-context :static)
                        (and (null caller) (null plpgsql-context)))
                    (zerop *plpgsql-subtransaction-depth*)))
             (result (evaluate-stored-scalar-routine routine arguments (getf (cdddr call) :routine-input-collation)
                                                     nil (when (eq :sql (pg-routine-language routine)) fields))))
        (when fields
          (when (eq result +null+) (ereport "XX000" "procedure returned null record"))
          (let ((row (sql-record-values result)))
            (when output-variables
              (assign-plpgsql-select-row output-variables row targets))
            (values row targets)))))))

(defun exec-call (stream ast)
  (let ((segment *plpgsql-transaction-segment*))
    (multiple-value-bind (row targets) (invoke-call-statement ast)
      (when targets
        (unless *call-result-format-codes*
          (send-row-description stream (mapcar #'target->result-column targets)))
        (let ((*select-result-formats* *call-result-format-codes*))
          (flet ((send-row () (send-select-data-row stream row targets)))
            (if (= segment *plpgsql-transaction-segment*)
                (send-row)
                (call-with-fresh-routine-snapshot #'send-row)))))
      (if *call-suspend-result-p*
          (suspend-extended-portal stream)
          (send-command-complete stream "CALL")))))
