;;;; Walk planned routine calls, retain partition reads and bind portal inlining.

(in-package #:pg)

(defun planned-stored-routine (node &optional routine-map)
  "Exclude a new OID under the old name. When binding a portal,
use only the routine definitions accepted by the owning backend."
  (let ((signature (getf (cdddr node) :routine-signature)))
    (when signature
      (let ((routine (if routine-map (gethash signature routine-map)
                         (with-catalog-read-lock (visible-stored-routine signature)))))
        (when (and routine (eql (pg-routine-oid routine) (getf (cdddr node) :routine-oid)))
          routine)))))

(defun inline-sql-reader-expression-p (statement query routine arguments)
  "Follow nested readers only through a substitutable scalar SELECT.
The portal's arithmetic evaluator excludes stored calls. The planner
can still inline a wrapper containing such calls and lock their tables."
  (let* ((expression (getf (first (getf query :targets)) :expr))
         (strict (pg-routine-strict-p routine))
         (volatility (pg-routine-volatility routine)))
    (and expression
         (null (rest (getf query :targets)))
         (loop for (key value) on statement by #'cddr
               always (or (null value) (member key '(:type :targets))))
         (not (or (getf query :sublinks) (getf query :aggregates) (getf query :set-functions)))
         (if (eq (pg-routine-result-type routine) :record)
             (eql (expression-named-row-type-oid expression) (pg-routine-result-row-type-oid routine))
             (sql-assignment-coercion-p (expr-type expression) (pg-routine-result-type routine)))
         (not (some-local-plan-expression
               (lambda (node walk)
                 (declare (ignore walk))
                 (case (first node)
                   (:func
                    (let* ((called (planned-stored-routine node))
                           (kind (if called (pg-routine-volatility called)
                                     (analyzed-native-call-volatility node))))
                      (or (and strict (not (if called (pg-routine-strict-p called)
                                               (default-strict-function-p node))))
                          (case volatility
                            (:immutable (not (eq kind :immutable)))
                            (:stable (not (member kind '(:immutable :stable))))))))
                   ((:case :coalesce :nullif :is-null :is-bool :and :or) strict)))
               expression))
         (sql-inline-unused-arguments routine arguments expression))))

(defun planned-literal-value (form)
  "Return the value for a constant test, or :UNKNOWN when execution must decide."
  (if (immutable-literal-expression-p form)
      (handler-case (eval-expr form #())
        (pg-error (e) (routine-planning-fallback e :unknown)))
      :unknown))

(defun include-sql-routine-partition-reads (prepared routine call &optional active)
  "Account for the locks inline_function takes while analyzing a body,
even if it rejects inlining. A successful expansion can expose further
calls. Stop at recursive references, as in clauses.c."
  (when (and (eq (pg-routine-language routine) :sql) (not (pg-routine-returns-set-p routine))
             (or (not (eq (pg-routine-result-type routine) :record))
                 (pg-routine-result-row-type-oid routine))
             (not (and (pg-routine-strict-p routine)
                       (some (lambda (arg) (and arg (eq (planned-literal-value arg) +null+))) (third call))))
             (not (member (pg-routine-oid routine) active)) (< (length active) 64))
    (handler-case
        (let* ((body (parsed-stored-routine-body routine))
               (statement (first body))
               (collation (getf (cdddr call) :routine-input-collation)))
          (when (and (null (rest body)) (eq (getf statement :type) :select))
            (with-sql-routine-analysis (routine collation)
              (let* ((*prepared-routine-bindings* (make-prepared-routine-bindings :search-path (effective-sql-search-path)))
                     (*prepared-coercions* nil)
                     (*record-prepared-coercions-p* nil)
                     (*select-analysis-only-p* t)
                     (query (prepare-select statement))
                     (reads (prepared-routine-bindings-relations *prepared-routine-bindings*)))
                (when reads
                  (loop for (table) being the hash-values of reads
                        when (pg-class-partitioning table)
                          do (pushnew table (getf prepared :routine-partition-reads) :test #'eq)))
                (when (inline-sql-reader-expression-p statement query routine (third call))
                  (let ((active (cons (pg-routine-oid routine) active)))
                    (map-planned-routine-calls
                     (substitute-inline-sql-arguments query (third call))
                     (lambda (node)
                       (check-for-interrupts)
                       (let ((nested (planned-stored-routine node)))
                         (when nested
                           (setf prepared (include-sql-routine-partition-reads prepared nested node active))))))))))))
      ;; A body installed with check_function_bodies off may only be
      ;; reachable in a skipped arm. Leave its errors to actual execution.
      (pg-error (e) (routine-planning-fallback e))))
  prepared)

(defun unreachable-portal-operands (node skipped)
  "Exclude arms a constant test discards before SQL function inlining.
Keep the analyzed tree intact for execution and statement identity."
  (case (first node)
    (:case
        (loop with done
              for (test value) in (second node)
              do (if done
                     (progn (push test skipped) (push value skipped))
                     (case (planned-literal-value test)
                       (:unknown)
                       ((t) (setf done t))
                       (otherwise (push value skipped))))
              finally (when done (push (third node) skipped))))
    ((:and :or)
     (when (eq (planned-literal-value (second node)) (eq (first node) :or))
       (push (third node) skipped)))
    (:coalesce
     (loop for (first . rest) on (second node)
           for value = (planned-literal-value first)
           unless (or (eq value +null+) (eq value :unknown))
             do (setf skipped (append rest skipped)) (return))))
  skipped)

(defun map-planned-routine-calls (prepared function)
  "Visit stored scalar calls the planner can reach. Demanded defaults
belong to the statement too. Traverse their folded copies, leaving
unused defaults and dead branches out of the reader set."
  (declare (dynamic-extent function))
  (let ((skipped nil)
        (defaults (getf prepared :column-defaults)))
    (labels ((skip-p (node) (member node skipped :test #'eq))
             (descend-p (state)
               (unless (skip-p state)
                 (dolist (definition (getf state :ctes))
                   (when (zerop (sql-cte-references definition))
                     (push (sql-cte-prepared definition) skipped)))
                 t))
             (visit (node depth)
               (declare (ignore depth))
               (unless (skip-p node)
                 (setf skipped (unreachable-portal-operands node skipped))
                 (when (and (eq (first node) :func)
                            (not (getf (cdddr node) :bootstrap-routine-oid))
                            (getf (cdddr node) :routine-signature))
                   (funcall function node)))))
      (visit-prepared-query-expressions #'visit prepared 0 nil #'descend-p #'skip-p)
      (when (and defaults (plusp (hash-table-count defaults)))
        (visit-prepared-query-expressions
         #'visit (list :targets (loop for expression being the hash-values of defaults
                                      collect (list :expr expression))) 0 nil nil #'skip-p)))))

(defun include-dml-routine-partition-reads (prepared)
  "Collect the reader locks PostgreSQL obtains while considering SQL
function inlining before the modification snapshot. Leave execution
and volatility to the ordinary DML expression evaluator."
  (when (and *backend*
             (or (backend-catalog-transaction *backend*)
                 (with-catalog-read-lock
                   (plusp (hash-table-count (database-routines (current-database)))))))
    (map-planned-routine-calls
     prepared
     (lambda (node)
       (let ((routine (planned-stored-routine node)))
         (when routine
           (setf prepared (include-sql-routine-partition-reads prepared routine node)))))))
  prepared)

(defun bind-select-portal-inline-routines (prepared routine-map)
  "Attach admitted SQL bodies to analyzed calls owned by this portal plan."
  (when (plusp (hash-table-count routine-map))
    (flet ((bind-call (node)
             (let ((routine (planned-stored-routine node routine-map)))
               (when routine
                 (multiple-value-bind (admitted-p unused identity-p expression)
                     (portal-inline-sql-routine-p routine (third node)
                                                  (getf (cdddr node) :routine-input-collation))
                   (unless admitted-p
                     (setf prepared (include-sql-routine-partition-reads prepared routine node)))
                   (when admitted-p
                     (setf (getf (cdddr node) :portal-inline-routine) routine)
                     (when (and (zerop unused) (consp (third node)) (null (rest (third node))))
                       (multiple-value-bind (evaluate measure)
                           (make-portal-unary-routine-evaluator routine expression)
                         (when evaluate
                           (setf (getf (cdddr node) :portal-unary-routine-evaluator) evaluate))
                         (when measure
                           (setf (getf (cdddr node) :portal-unary-routine-length-evaluator) measure))))
                     (when identity-p
                       (setf (getf (cdddr node) :portal-inline-identity-p) t))
                     (when (plusp unused)
                       (setf (getf (cdddr node) :portal-inline-unused-arguments) unused))))))))
      (map-planned-routine-calls prepared #'bind-call)))
  prepared)
