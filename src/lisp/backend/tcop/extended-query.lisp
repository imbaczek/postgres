;;;; Extended query protocol state and bounded frame parsing.

(in-package #:pg)

(defstruct extended-statement ast
           ;; Empty statements retain raw OIDs until Bind. Others use analyzed type IDs.
           types activity-text coercions routine-bindings parameter-scan
           (result-signature nil :read-only t))

(defstruct extended-portal statement values (executed-p nil)
           (returns-rows-p nil :read-only t)
           result-columns result-formats bound-call call-failed-p sql-cursor-p cursor-on-row-p
           scroll-spool scroll-p (cursor-position 0)
           hold-p hold-owner hold-targets held-p (hold-row-offset 0)
           fetch-owner fetch-iterator fetch-targets fetch-ready-p fetch-failed-p
           execution show-rows explain-output (explain-offset 0) explain-failed-p)

(defstruct extended-select-execution owner plan targets iterator observation queryid terminal-rescan (at-end-p nil) (failed-p nil))

(defstruct extended-dml-execution owner prepared targets spool store iterator observation queryid
           (ready-p nil) (at-end-p nil) (failed-p nil))

(defvar *extended-execute-keep-deadline-p* nil
  "True when an Execute leaves the current command deadline armed.")

(defmacro with-portal-failure-guard ((&body on-error) &body body)
  "Run BODY, executing ON-ERROR before re-signaling if an unhandled ERROR escapes."
  (let ((condition (gensym "CONDITION")))
    `(handler-case (progn ,@body)
       (error (,condition)
         ,@on-error
         (error ,condition)))))

(defun check-extended-binary-exact-length (bytes expected parameter-number
                                           &optional (short-message "insufficient data left in message"))
  (let ((len (length bytes)))
    (when (< len expected)
      (ereport "08P01" "~a" short-message))
    (when (> len expected)
      (report-extended-binary-trailing-data parameter-number))))

(defun extended-portal-select-p (portal)
  (eq (getf (extended-statement-ast (extended-portal-statement portal)) :type) :select))

(defun call-with-extended-bind-spool (input size function)
  "Read SIZE bytes into a checksummed anonymous spool, scoped to FUNCTION."
  (unless (<= 0 size (- +max-query-message-size+ 4))
    (malformed-protocol-message "invalid Bind message length"))
  (let ((owner (make-logical-wire-field-owner)))
    (unwind-protect
         (let ((output (logical-wire-field-open owner))
               (buffer (make-array 65536 :element-type '(unsigned-byte 8)))
               (remaining size))
           (multiple-value-bind (sink metrics) (logical-encoding-sink size output)
             (loop while (plusp remaining) do
               (let* ((count (min remaining (length buffer)))
                      (end (with-backend-client-read-wait
                             (read-sequence buffer input :end count))))
                 (when (zerop end)
                   (error "connection ended during Bind body"))
                 (funcall sink (if (= end (length buffer)) buffer (subseq buffer 0 end)))
                 (decf remaining end)))
             (finish-output output)
             (unless (file-position output 0)
               (error "cannot seek Bind spool"))
             (multiple-value-bind (written crc) (funcall metrics)
               (unless (= written size) (error "invalid Bind spool size"))
               (funcall function output crc))))
      (close-logical-wire-field-owner owner))))

(defstruct extended-bind-spool stream size crc)

(defun extended-verify-bind-spool (spool)
  "Verify the complete raw Bind before using its metadata or values."
  (let ((stream (extended-bind-spool-stream spool))
        (remaining (extended-bind-spool-size spool))
        (buffer (make-array 65536 :element-type '(unsigned-byte 8))))
    (unless (file-position stream 0) (error "cannot seek Bind spool"))
    (multiple-value-bind (sink metrics) (logical-encoding-sink remaining)
      (loop while (plusp remaining) do
        (let* ((count (min remaining (length buffer)))
               (end (read-sequence buffer stream :end count)))
          (when (zerop end) (error "truncated Bind spool"))
          (funcall sink (if (= end (length buffer)) buffer (subseq buffer 0 end)))
          (decf remaining end)))
      (multiple-value-bind (size crc) (funcall metrics)
        (unless (and (= size (extended-bind-spool-size spool))
                     (= crc (extended-bind-spool-crc spool)))
          (error "Bind spool checksum mismatch")))))
  (values))

(defun extended-parse-bind-spool (spool)
  "Parse a complete spooled Bind without materializing its parameter fields."
  (let ((stream (extended-bind-spool-stream spool))
        (remaining (extended-bind-spool-size spool)))
    (unless (file-position stream 0) (error "cannot seek Bind spool"))
    (labels ((next-octet ()
               (when (zerop remaining) (malformed-protocol-message "truncated extended query message"))
               (let ((value (read-byte stream nil nil)))
                 (unless value (error "truncated Bind spool"))
                 (decf remaining)
                 value))
             (uint (count)
               (loop repeat count for value = (next-octet)
                     for result = value then (logior (ash result 8) value)
                     finally (return result)))
             (cstring ()
               (let ((bytes (make-array 32 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)))
                 (loop for value = (next-octet) until (zerop value) do (vector-push-extend value bytes))
                 (bytes->string bytes)))
             (field ()
               (let ((size (uint 4)))
                 (if (= size #xffffffff) nil
                     (progn
                       (unless (<= size remaining) (malformed-protocol-message "truncated extended query message"))
                       (let ((offset (file-position stream)))
                         (unless (file-position stream (+ offset size)) (error "cannot seek Bind spool"))
                         (decf remaining size)
                         (cons offset size)))))))
      (let* ((portal (cstring)) (statement (cstring))
                                (formats (loop repeat (uint 2) collect (uint 2)))
                                (values (loop repeat (uint 2) collect (field)))
                                (results (loop repeat (uint 2) collect (uint 2))))
        (unless (zerop remaining) (malformed-protocol-message "extended query message has trailing bytes"))
        (list :bind portal statement formats values results)))))

(defun extended-bind-spool-field (spool range)
  "Materialize only the requested parameter from SPOOL."
  (let* ((stream (extended-bind-spool-stream spool))
         (size (cdr range))
         (bytes (make-array size :element-type '(unsigned-byte 8))))
    (unless (file-position stream (car range)) (error "cannot seek Bind spool field"))
    (loop for position = 0 then next
          while (< position size)
          for next = (read-sequence bytes stream :start position)
          do (when (= next position) (error "truncated Bind spool field")))
    bytes))

(defstruct extended-query-state
  (statements (make-hash-table :test #'equal))
  (portals (make-hash-table :test #'equal))
  (ignore-until-sync nil)
  (in-cycle-p nil)
  (statement-deadline nil)
  (executed-in-cycle-p nil)
  (implicit-p nil))

(defvar *extended-query-state* nil)

(defun extended-query-state-for-backend (backend)
  "Get or initialize session state on the owning backend's frontend thread.
The state survives transaction boundaries until terminal backend cleanup."
  (or (backend-extended-query-state backend)
      (setf (backend-extended-query-state backend) (make-extended-query-state))))

(defun extended-backend-holds-snapshot-p (backend)
  "Tell wraparound whether BACKEND must run to retire its portal pins."
  (some (lambda (owner)
          (let ((registration (query-execution-owner-snapshot-registration owner)))
            (and (eq backend (query-execution-owner-backend owner))
                 (or (snapshot-registration-active-p registration)
                     (snapshot-registration-releasing-p registration)))))
        (query-execution-owners-for-backend backend)))

(defun extended-select-execution-for (portal)
  (let ((execution (extended-portal-execution portal)))
    (when (extended-select-execution-p execution) execution)))

(defun extended-dml-execution-for (portal)
  (let ((execution (extended-portal-execution portal)))
    (when (extended-dml-execution-p execution) execution)))

(defun invalidate-extended-dml-execution (execution)
  (setf (extended-dml-execution-failed-p execution) t
        (extended-dml-execution-observation execution) nil
        (extended-dml-execution-prepared execution) nil
        (extended-dml-execution-targets execution) nil
        (extended-dml-execution-iterator execution) nil
        (extended-dml-execution-store execution) nil
        (extended-dml-execution-spool execution) nil)
  (values))

(defun close-extended-select-execution (portal failed-p discard-observation-p)
  (let ((execution (extended-select-execution-for portal)))
    (when execution
      (when failed-p (setf (extended-select-execution-failed-p execution) t))
      (multiple-value-bind (closed failures)
          (close-query-execution-owner (extended-select-execution-owner execution))
        (unless closed (return-from close-extended-select-execution (values nil failures))))
      (finish-statement-observation
       (extended-select-execution-observation execution)
       (if (or discard-observation-p (extended-select-execution-failed-p execution))
           :failed :success))
      (setf (extended-select-execution-observation execution) nil
            (extended-select-execution-plan execution) nil
            (extended-select-execution-targets execution) nil
            (extended-select-execution-terminal-rescan execution) nil
            (extended-select-execution-iterator execution) nil)
      (unless failed-p
        (setf (extended-portal-execution portal) nil))))
  t)

(defun extended-close-portal (portal &optional failed-p discard-observation-p)
  ;; Failed cleanup keeps its owner reachable for retry. After cleanup, a
  ;; failed portal retains its execution marker to reject resumption. Normal
  ;; close clears the execution slot.
  (setf (extended-portal-show-rows portal) nil
        (extended-portal-explain-output portal) nil)
  (let ((owner (extended-portal-hold-owner portal)))
    (when owner
      (multiple-value-bind (closed failures) (close-query-execution-owner owner)
        (unless closed (return-from extended-close-portal (values nil failures))))
      (setf (extended-portal-hold-owner portal) nil
            (extended-portal-hold-targets portal) nil
            (extended-portal-scroll-spool portal) nil)))
  (let ((owner (extended-portal-fetch-owner portal)))
    (when owner
      (when failed-p (setf (extended-portal-fetch-failed-p portal) t))
      (multiple-value-bind (closed failures) (close-query-execution-owner owner)
        (unless closed (return-from extended-close-portal (values nil failures))))
      (setf (extended-portal-fetch-owner portal) nil
            (extended-portal-fetch-iterator portal) nil
            (extended-portal-fetch-targets portal) nil)))
  (multiple-value-bind (closed failures)
      (close-extended-select-execution portal failed-p discard-observation-p)
    (unless closed (return-from extended-close-portal (values nil failures))))
  (let ((execution (extended-dml-execution-for portal)))
    (when execution
      (when failed-p (setf (extended-dml-execution-failed-p execution) t))
      (multiple-value-bind (closed failures)
          (close-query-execution-owner (extended-dml-execution-owner execution))
        (unless closed (return-from extended-close-portal (values nil failures))))
      (invalidate-extended-dml-execution execution)
      (unless failed-p
        (setf (extended-portal-execution portal) nil))))
  t)

(defun extended-drop-portal (state name)
  (let ((portal (gethash name (extended-query-state-portals state))))
    (when portal
      (remhash name (extended-query-state-portals state))
      (unless (extended-close-portal portal)
        (ereport "58030" "portal cleanup remains incomplete"))))
  (values))

(defun capture-savepoint-portals ()
  (when *extended-query-state*
    (loop for portal being the hash-values of (extended-query-state-portals *extended-query-state*)
          collect portal)))

(defun restore-savepoint-portals (checkpoint)
  (when *extended-query-state*
    (let* ((portals (extended-query-state-portals *extended-query-state*))
           (discard
             (loop for name being the hash-keys of portals using (hash-value portal)
                   unless (member portal checkpoint :test #'eq) collect name)))
      (dolist (name discard)
        (let ((portal (gethash name portals)))
          (unless (extended-close-portal portal nil t)
            (ereport "58030" "portal cleanup remains incomplete"))
          (remhash name portals))))))

(defun make-extended-portal-execution-owner (portal &key suppress-datum-origins defer-temp-p)
  "Capture the portal's parameters and result settings in its owner."
  (let ((*query-parameter-types* (extended-statement-types (extended-portal-statement portal)))
        (*query-parameter-values* (extended-portal-values portal))
        (*select-result-formats* (extended-portal-result-formats portal))
        (*select-expected-result-columns* (extended-portal-result-columns portal))
        (*select-suppress-description* t)
        (*datum-origin-capture* (unless suppress-datum-origins *datum-origin-capture*)))
    (make-query-execution-owner :defer-temp-p defer-temp-p)))

(defmacro with-extended-portal-initialization ((portal execution) &body body)
  "Attach the execution before acquisition so cleanup can retire a partial Bind."
  (let ((actual-portal (gensym "PORTAL-"))
        (complete (gensym "COMPLETE-")))
    `(let ((,actual-portal ,portal)
           (,complete nil))
       (unwind-protect
            (progn
              (setf (extended-portal-execution ,actual-portal) ,execution)
              (multiple-value-prog1 (progn ,@body)
                (setf ,complete t)))
         (unless ,complete (extended-close-portal ,actual-portal))))))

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

(defun plain-count-projection-p (ast prepared)
  "COUNT(*) has no input expression to retain. Check the original spelling
and the native aggregate so a routine or a folded argument cannot qualify."
  (let ((targets (getf ast :targets))
        (aggregates (getf prepared :aggregates)))
    (and (null (rest targets))
         (equal (getf (first targets) :expr) '(:func "count" nil :call-star t))
         (null (rest aggregates))
         (eq (getf (first aggregates) :kind) :count)
         (getf (first aggregates) :native-oid))))

(defun plain-scan-projection-p (ast relations &optional ordered-p count-p)
  "Exclude extra relations, computed targets and clauses with their own dependencies."
  (let ((spec (first relations)))
    (and spec (null (rest relations))
         (not (getf spec :virtual-p))
         (stringp (getf ast :from))
         (getf spec :table)
         (not (pg-class-view-definition (getf spec :table)))
         (loop for (key value) on ast by #'cddr
               always (or (null value)
                          (and ordered-p (member key '(:order-by :limit)))
                          (member key '(:type :targets :from :from-alias :where :normalized-statement-text))))
         (or count-p (every (lambda (target) (let ((expr (getf target :expr)))
                                               (and (consp expr) (eq (first expr) :column))))
                            (getf ast :targets))))))

(defvar *simple-scan-cache* nil
  "Connection-local pair of a literal plan and its admitted parameter scan.")

(defstruct simple-scan-plan
  generation index plan columns queryid (planner #'plan-prepared-select) literal-template ordered-syntax)

(defvar *simple-range-cache* nil
  "Separate connection-local plan and admission for non-point statements.")

(defun simple-scan-cache-slot (ast)
  "Keep changing ranges from evicting reusable point probes. This syntax
check only chooses a slot. Both slots require full validation on every hit."
  (let ((where (getf ast :where)))
    (if (and (eq (first where) :binop) (equal (second where) "="))
        *simple-scan-cache*
        *simple-range-cache*)))

(defun simple-expression-probe (raw qual)
  "Recognize a native unary integer key compared with a literal, optionally
alongside a fixed integer filter. Check the syntax before trusting analysis
so a folded routine or a subquery cannot hide a dependency."
  (labels ((match (call literal analyzed operand syntax-filter filter)
             (when (and (eq (first call) :func)
                        (consp (third call)) (null (rest (third call)))
                        (consp (first (third call)))
                        (eq (first (first (third call))) :column)
                        (let ((source (if (eq (first literal) :cast) (second literal) literal)))
                          (and (eq (first source) :const) (integerp (second source))))
                        (native-unary-integer-column analyzed)
                        (or (not syntax-filter)
                            (reusable-scan-qualification-p syntax-filter filter nil)))
               (let ((value (expression-index-probe-value operand (expr-type analyzed))))
                 (when value (values analyzed operand value filter literal)))))
           (probe (syntax term &optional syntax-filter filter)
             (when (and (eq (first syntax) :binop) (equal (second syntax) "=")
                        (eq (first term) :binop) (equal (second term) "="))
               (if (eq (first (third syntax)) :func)
                   (match (third syntax) (fourth syntax) (third term) (fourth term) syntax-filter filter)
                   (match (fourth syntax) (third syntax) (fourth term) (third term) syntax-filter filter)))))
    (if (and (eq (first raw) :and) (eq (first qual) :and))
        (multiple-value-bind (call operand value filter literal)
            (probe (second raw) (second qual) (third raw) (third qual))
          (if call (values call operand value filter literal)
              (probe (third raw) (third qual) (second raw) (second qual))))
        (probe raw qual))))

(defun simple-expression-scan-index (table raw qual)
  "A sole expression key has value-independent equality selectivity.
Keep the other filter intact so proving a partial predicate still uses
the original constants. The normal planner must select this index."
  (multiple-value-bind (call operand value filter literal) (simple-expression-probe raw qual)
    (when call
      (with-write-lock
        (let* ((indexes (table-indexes table))
               (index (first indexes))
               (keys (and index (pg-index-expression-keys index))))
          (when (and (consp (first keys)) (null (rest indexes)) (null (rest keys))
                     (pg-index-valid-p index) (index-expression-identical-p (first keys) call)
                     (index-predicate-implied-p (pg-index-predicate index) (where-conjuncts filter)))
            (values index operand value (list :parameter 1 :type (expr-type call) :typmod -1) literal)))))))

(defun changing-ordered-bound (ast prepared previous)
  "Recognize one varying integer endpoint after a successful ordered scan.
The prior syntax is only a hint. Plan the parameterized query from fresh
analysis and let the normal planner choose the index and scan direction."
  (let ((terms (and previous (getf prepared :limit) (where-conjuncts (getf ast :where)))))
    ;; A different path can evaluate a residual on more rows before
    ;; LIMIT. Keep potentially throwing arithmetic on literal plans.
    (unless (and terms
                 (every (lambda (term)
                          (and (eq (first term) :binop)
                               (eq (first (third term)) :column)
                               (eq (first (fourth term)) :const)))
                        terms))
      (return-from changing-ordered-bound nil))
    (loop for raw in terms
          for old in (where-conjuncts (getf previous :where))
          for qual in (where-conjuncts (getf prepared :where))
          unless (equal raw old)
            return
            (when (and (member (second raw) '("<" "<=" ">" ">=") :test #'equal)
                       (eq (first (third qual)) :col)
                       (eq (first (fourth qual)) :const))
              (let* ((operand (fourth qual))
                     (type (expr-type operand))
                     (value (second operand))
                     (literal (fourth raw))
                     (parameter (list* :parameter 1 (cddr operand))))
                (when (and (eq type (expr-type (third qual)))
                           (eql value (second literal))
                           (index-key-value-fits-p value type type)
                           (let ((match (bind-literal-scan-template ast literal parameter (getf prepared :table))))
                             (and match (funcall match previous))))
                  (values :ordered operand value parameter literal)))))))

(defun ordered-literal-scan-p (ast prepared)
  "Admit column ordering and integer bounds for validated scan templates.
PREPARE-SELECT-ROW-COUNT leaves nonliteral counts as expression trees."
  (and (or (null (getf ast :limit)) (integerp (getf prepared :limit)))
       (every (lambda (item) (eq (first (getf item :expr)) :column)) (getf ast :order-by))
       (every (lambda (entry) (member (caar entry) '(:col :sort-output))) (getf prepared :order))
       (reusable-scan-qualification-p (getf ast :where) (getf prepared :where) nil)))

(defun simple-scan-index (ast prepared &optional cached)
  "Admit parameterized equalities or fully matched integer scans."
  (let ((raw (getf ast :where))
        (qual (getf prepared :where))
        (table (getf prepared :table))
        (order (getf ast :order-by))
        (count-p (and (getf prepared :aggregate-p) (plain-count-projection-p ast prepared))))
    (unless (and table (member (first raw) '(:binop :and))
                 (plain-scan-projection-p ast (getf prepared :relations) order count-p)
                 (eq table (getf (first (getf prepared :relations)) :table)))
      (return-from simple-scan-index nil))
    (when count-p
      (return-from simple-scan-index
        (and (not order) (reusable-scan-qualification-p raw qual nil) :exact)))
    (when order
      (return-from simple-scan-index
        (when (ordered-literal-scan-p ast prepared)
          (multiple-value-bind (index operand value parameter literal)
              (changing-ordered-bound ast prepared (and cached (simple-scan-plan-ordered-syntax cached)))
            (values (or index :exact) operand value parameter literal)))))
    (when (and (or (eq (first raw) :and) (member (second raw) '("<" ">" "<=" ">=") :test #'equal))
               (reusable-scan-qualification-p raw qual nil))
      (return-from simple-scan-index :exact))
    (when (or (eq (first raw) :and) (eq (first (third raw)) :func) (eq (first (fourth raw)) :func))
      (return-from simple-scan-index (simple-expression-scan-index table raw qual)))
    (when (and (equal (second raw) "=")
               (eq (first (third raw)) :column) (eq (first (fourth raw)) :const)
               (eq (first qual) :binop) (equal (second qual) "=")
               (eq (first (third qual)) :col) (eq (first (fourth qual)) :const))
      (let* ((column (third qual))
             (argument (fourth qual))
             (type (expr-type column)))
        (when (and (member type '(:int2 :int4 :int8 :uuid :text :varchar))
                   (eq type (expr-type argument))
                   (index-key-value-fits-p (second argument) type type))
          (with-write-lock
            (let* ((indexes (table-indexes table))
                   (index (first indexes)))
              (when (and index (null (rest indexes)) (pg-index-valid-p index)
                         (pg-index-unique-p index) (not (pg-index-predicate index))
                         (not (index-has-expressions-p index))
                         (null (rest (pg-index-columns index)))
                         (eql (first (pg-index-columns index)) (second column)))
                (values index argument (second argument) (list* :parameter 1 (cddr argument)) (fourth raw))))))))))

(defun literal-scan-source-current-p (current path table columns dml-p)
  "Reopen the original name before accepting a saved literal plan."
  (and (equal path (effective-sql-search-path))
       (with-write-lock
         (and (eq table (if dml-p
                            (let ((target (getf current :table)))
                              (refresh-dml-catalog-bindings target)
                              (resolve-table-or-error target t))
                            (select-table-or-error (getf current :from))))
              (eq columns (pg-class-columns table))))))

(defun bind-literal-scan-template (ast literal parameter table &optional dml-p)
  "Match the complete parsed query except for the one proven key literal.
Use the normal comparison input conversion for a quoted key, without
applying the column length limit. A numeric input must retain its parsed
width and fit any explicit cast and the key. Reopen the source before
converting so name resolution errors retain precedence."
  (let* ((cast-p (eq (first literal) :cast))
         (source (if cast-p (second literal) literal))
         (input (second source))
         (type (expr-type parameter))
         (cast-type (if cast-p (third literal) type))
         (quoted (stringp input))
         (input-type (and (integerp input) (sql-integer-literal-type input)))
         (path (effective-sql-search-path))
         (columns (pg-class-columns table)))
    (when (if quoted (not cast-p)
              (and (member input-type '(:int4 :int8)) (member cast-type '(:int2 :int4 :int8))))
      (lambda (current)
        (let ((value nil))
          (labels ((match (old new)
                     (cond ((eq old source)
                            ;; Reject a shared literal node on its second occurrence.
                            (when (and (null value) (consp new) (eq (first new) :const)
                                       (equal (cddr old) (cddr new)))
                              (setf value (second new))))
                           ((consp old)
                            (and (consp new) (match (car old) (car new)) (match (cdr old) (cdr new))))
                           (t (equal old new)))))
            (when (and (match ast current) value
                       (if quoted (stringp value)
                           (and (integerp value)
                                (eq input-type (sql-integer-literal-type value))
                                (index-key-value-fits-p value input-type cast-type)
                                (index-key-value-fits-p value cast-type type)))
                       (literal-scan-source-current-p current path table columns dml-p))
              (values (if quoted (cast-sql-text-literal value type -1) value) parameter))))))))

(defun literal-dml-template (ast prepared generation)
  "Retain only a single-table integer equality and fixed, pure assignments.
Check syntax as well as analyzed expressions so folding cannot hide a routine.
Rebuild the qualification for each key. Executor state, index choice, relation
admission, row checks and command snapshots remain statement-local."
  (let* ((raw (getf ast :where))
         (qual (getf prepared :where))
         (literal (when (eq (first raw) :binop) (fourth raw)))
         (argument (when (eq (first qual) :binop) (fourth qual)))
         (table (getf prepared :table))
         (planner #'prepare-dml-subqueries))
    (labels ((integer-expression-p (form)
               (and (consp form)
                    (case (first form)
                      (:column t)
                      (:const (typep (second form) '(signed-byte 64)))
                      (:binop (and (member (second form) '("+" "-" "*") :test #'equal)
                                   (integer-expression-p (third form))
                                   (integer-expression-p (fourth form))))))))
      (unless (and (stringp (getf ast :table))
                   (loop for (key value) on ast by #'cddr
                         always (or (null value) (member key '(:type :table :alias :where :sets))))
                   (eq (first literal) :const) (equal (second raw) "=")
                   (eq (first (third raw)) :column) (integerp (second literal))
                   (eq (first argument) :const) (equal (second qual) "=")
                   (eq (first (third qual)) :col) (eql (second literal) (second argument))
                   (member (expr-type argument) '(:int2 :int4 :int8))
                   (eq (expr-type (third qual)) (expr-type argument))
                   (every (lambda (item)
                            (and (stringp (getf item :column))
                                 (not (getf item :indices)) (not (getf item :slice))
                                 (integer-expression-p (getf item :expr))))
                          (getf ast :sets))
                   (every #'batch-integer-update-assignment-p (getf prepared :sets)))
        (return-from literal-dml-template nil)))
    (let ((bind (bind-literal-scan-template ast literal argument table t)))
      (when bind
        (let ((base (copy-list prepared)))
          (remf base :where)
          (lambda (current)
            (when (and (eq planner #'prepare-dml-subqueries)
                       (eql generation *catalog-durable-generation*))
              (let ((value (funcall bind current)))
                (when (and value (eql generation *catalog-durable-generation*))
                  (list* :where (list* :binop "=" (third qual)
                                       (list* :const value (cddr argument)) (cddddr qual))
                         base))))))))))

(defun simple-statement-syntax (ast)
  ;; Batch activity text has already been published. Match the parsed statement.
  (if (eq (first ast) :activity-statement-text) (cddr ast) ast))

(defun prepare-simple-dml (ast)
  "Try the last simple mutation after publishing its original activity text."
  (let* ((syntax (simple-statement-syntax ast))
         (cached (car *simple-dml-cache*))
         (generation *catalog-durable-generation*))
    (or (and cached (funcall cached syntax))
        (let ((prepared (prepare-dml-subqueries ast)))
          (setf (car *simple-dml-cache*)
                (when (eql generation *catalog-durable-generation*)
                  (literal-dml-template syntax prepared generation)))
          prepared))))

(defun simple-scan-plan-current-p (cached generation)
  "Check the planner and catalog again after opening the relation."
  (and (eq #'plan-prepared-select (simple-scan-plan-planner cached))
       (eql generation (simple-scan-plan-generation cached))
       (eql generation *catalog-durable-generation*)))

(defun chosen-literal-scan-index (plan ast)
  "Inspect the winning path once. Only an ordered LIMIT range can
suggest parameterizing an endpoint on a subsequent query."
  (let* ((prepared (query-plan-prepared plan))
         (spec (first (getf prepared :relations)))
         (chosen (select-reader-index spec)))
    (when (and chosen (not (pg-index-predicate chosen))
               (not (index-has-expressions-p chosen)))
      (let* ((path (getf spec :path))
             (range (and path (select-scan-path-range path))))
        (values chosen (and (getf ast :order-by) (getf prepared :limit)
                            range (select-index-range-ordered-p range) range))))))

(defun prepare-simple-scan-result (ast prepared cache generation index operand value parameter &optional literal queryid)
  "Reuse the physical shape after fresh analysis or a validated template match.
A NIL PREPARED means the template checked the entire statement. Only
parameterized matches need to install a new value.
Return an admitted scan only for a validated match. Each execution registers
fresh readers and uses its statement snapshot and literal. Clear both cache entries
until admission succeeds."
  (let* ((exact-p (eq index :exact))
         (original (and (eq index :ordered) (copy-list prepared)))
         (ordered-range nil)
         (qual (getf prepared :where))
         (cached (shiftf (car cache) nil))
         (admitted (shiftf (cdr cache) nil))
         (plan (and cached (simple-scan-plan-plan cached)))
         (previous (and plan (query-plan-prepared plan))))
    (when parameter
      (let ((values (vector value)) (types (vector (expr-type parameter))))
        (if *query-execution-owner*
            (setf (query-execution-owner-binding *query-execution-owner* '*query-parameter-values*) values
                  (query-execution-owner-binding *query-execution-owner* '*query-parameter-types*) types)
            ;; The immediate reader binds both specials for this statement only.
            (setf *query-parameter-values* values *query-parameter-types* types))))
    (unless prepared
      (return-from prepare-simple-scan-result
        (values plan (getf previous :targets) (simple-scan-plan-columns cached) cached admitted)))
    (when parameter
      (setf (getf prepared :where)
            (if (eq operand (fourth qual))
                (list* :binop (second qual) (third qual) parameter (cddddr qual))
                (subst parameter operand qual :test #'eq))))
    (when (and cached (eq index (simple-scan-plan-index cached))
               (eql queryid (simple-scan-plan-queryid cached))
               (simple-scan-plan-current-p cached generation)
               (eq (getf previous :table) (getf prepared :table))
               (equal (getf previous :where) (getf prepared :where))
               (equal (getf previous :order) (getf prepared :order))
               (eql (getf previous :limit) (getf prepared :limit))
               (equal (getf previous :targets) (getf prepared :targets)))
      (return-from prepare-simple-scan-result
        (values plan (getf previous :targets) (simple-scan-plan-columns cached) cached admitted)))
    (multiple-value-bind (plan targets columns) (prepare-select-result ast prepared)
      (when (or exact-p original)
        (multiple-value-setq (index ordered-range) (chosen-literal-scan-index plan ast))
        ;; Generic selectivity can favor a sort or leave this comparison
        ;; as a residual. In either case plan the original literal instead.
        (when (and original
                   (not (and ordered-range (eq index (simple-scan-plan-index cached))
                             (find parameter (select-index-range-runtime-terms ordered-range)
                                   :key #'sixth :test #'equal))))
          (return-from prepare-simple-scan-result (prepare-select-result ast original))))
      (values plan targets columns
              (when index
                (make-simple-scan-plan :generation generation :index index
                                       :plan plan :columns columns :queryid queryid
                                       :ordered-syntax (and ordered-range ast)
                                       :literal-template
                                       (cond
                                         (exact-p
                                          (let* ((table (getf prepared :table))
                                                 (layout (pg-class-columns table))
                                                 (path (effective-sql-search-path)))
                                            (lambda (current)
                                              (and (equal ast current)
                                                   (literal-scan-source-current-p current path table layout nil)))))
                                         (literal
                                          (bind-literal-scan-template ast literal parameter
                                                                      (getf prepared :table))))))))))

(defun simple-scan-eligible-p (cache)
  (and cache (not *query-plan-instrumentation-p*)
       (not *prepared-routine-bindings*)
       (not (backend-catalog-transaction *backend*))))

(defun match-simple-scan-template (ast cache generation)
  "Check the plan and the complete literal template before consuming the cache."
  (let* ((cached (car cache))
         (template (and cached (simple-scan-plan-literal-template cached))))
    (when (and template (cdr cache) (simple-scan-plan-current-p cached generation))
      (multiple-value-bind (value parameter) (funcall template ast)
        (when (and value (eql generation *catalog-durable-generation*))
          (prepare-simple-scan-result ast nil cache generation
                                      (simple-scan-plan-index cached) nil value parameter))))))

(defun tracked-point-syntax (ast)
  "Keep the deferred text renderer out of a cached literal template.
Only plain point probes vary a single leaf whose analyzed type survives
template validation. The caller retains the current message for reporting."
  (let* ((syntax (simple-statement-syntax ast))
         (qual (getf syntax :where)))
    (when (and (eq (first qual) :binop) (equal (second qual) "=")
               (eq (first (third qual)) :column) (eq (first (fourth qual)) :const))
      (if (eq (first syntax) :normalized-statement-text) (cddr syntax) syntax))))

(defun attach-select-observation (execution ast query-id store toplevel &optional ticks)
  "Keep query identity with the plan and all timing, rows and resources with the portal."
  (setf (extended-select-execution-queryid execution) query-id
        (extended-select-execution-observation execution)
        (begin-planned-statement-observation
         store toplevel query-id ticks (getf ast :normalized-statement-text))))

(defun prepare-observed-select-result (ast execution cache generation)
  "Fingerprint before parameterization. Like pgss_ExecutorStart, attach a
fresh execution observation even when the validated plan carries the ID.
Keep actual planning and its timing when planning statistics are requested."
  (multiple-value-bind (store toplevel) (statement-tracking-store)
    (let* ((observe (and *backend* *statement-statistics-store*))
           (timing (and store (statement-track-planning-p)))
           (syntax (and (not timing) (simple-scan-eligible-p cache)
                        (if observe (tracked-point-syntax ast) (simple-statement-syntax ast)))))
      (when (and syntax (or (not observe) (and (car cache) (simple-scan-plan-queryid (car cache)))))
        (multiple-value-bind (plan targets columns simple admitted)
            (match-simple-scan-template syntax cache generation)
          (when plan
            (when observe (attach-select-observation execution ast (simple-scan-plan-queryid simple) store toplevel))
            (return-from prepare-observed-select-result
              (values plan targets columns simple admitted)))))
      (with-statement-planning ((prepared (multiple-value-call #'bind-select-portal-inline-routines
                                            (prepare-select (or syntax ast) t)))
                                (query-id (when observe (statement-select-fingerprint prepared)))
                                ((plan targets columns simple admitted)
                                 (multiple-value-bind (index operand value parameter literal)
                                     (and syntax (simple-scan-index syntax prepared (car cache)))
                                   (if index
                                       (prepare-simple-scan-result syntax prepared cache generation index
                                                                   operand value parameter literal query-id)
                                       (prepare-select-result ast prepared))))
                                ticks timing)
        (when observe (attach-select-observation execution ast query-id store toplevel ticks))
        (values plan targets columns simple admitted)))))

(defstruct extended-parameter-scan plan bindings generation read-token columns formats relations nodes queryid
  terminal-rescan (builder #'bind-terminal-index-rescan))

(defun reusable-scan-qualification-p (raw analyzed key)
  "Match raw and analyzed trees so constant folding cannot hide dependencies.
KEY is the analyzed equality retained by the index path. Only that term
may use noninteger operands. With NIL KEY, exact scans must match the
entire integer predicate, including literal bounds and residual arithmetic."
  (labels ((operand-p (syntax expr)
             (and (member (expr-type expr) '(:int2 :int4 :int8))
                  ;; Analysis promotes mixed integer operands. Match the same
                  ;; syntax again underneath each implicit integer cast.
                  (if (eq (first expr) :cast)
                      (operand-p syntax (second expr))
                      (case (first syntax)
                        (:column (eq (first expr) :col))
                        (:parameter (eq (first expr) :parameter))
                        (:const (and (integerp (second syntax)) (eq (first expr) :const)))
                        (:binop (binary-p syntax expr '("+" "-" "*" "/" "%")))))))
           (binary-p (syntax expr operators)
             (and (eq (first expr) :binop)
                  (member (second syntax) operators :test #'equal)
                  (equal (second syntax) (second expr))
                  (operand-p (third syntax) (third expr))
                  (operand-p (fourth syntax) (fourth expr))))
           (qual-p (syntax expr)
             (case (first syntax)
               (:and (and (eq (first expr) :and)
                          (qual-p (second syntax) (second expr))
                          (qual-p (third syntax) (third expr))))
               (:binop
                (if (eq expr key)
                    (and (equal (second syntax) "=")
                         (or (and (eq (first (third syntax)) :column)
                                  (eq (first (fourth syntax)) :parameter))
                             (and (eq (first (fourth syntax)) :column)
                                  (eq (first (third syntax)) :parameter))))
                    (binary-p syntax expr '("=" "<>" "<" "<=" ">" ">=")))))))
    (qual-p raw analyzed)))

(defun reusable-parameter-scan-p (ast relations prepared)
  "Recognize a parameterized index scan eligible for reuse across Binds.
Require one ordinary table, a plain index and column projections. Check
the query syntax as well as the chosen path to exclude routines, subqueries
and other dependencies outside the cached scan."
  (let* ((spec (first relations))
         (path (getf spec :path))
         (qual (getf ast :where)))
    (and path (plain-scan-projection-p ast relations)
         (eq (select-scan-path-kind path) :index-scan)
         (select-scan-path-parameter-expr path)
         (not (pg-index-predicate (select-scan-path-index path)))
         (not (index-has-expressions-p (select-scan-path-index path)))
         (reusable-scan-qualification-p qual (getf prepared :where)
                                        (select-scan-path-qual path)))))

(defun parameter-scan-reader-nodes (spec)
  "Capture the heap, scan index and optional TOAST pair from an admitted scan."
  (list* (pg-class-relfilenode (getf spec :table))
         (pg-index-relfilenode (select-reader-index spec))
         (getf spec :registered-toast-nodes)))

(defun parameter-scan-storage-current-p (spec nodes)
  "Check physical identities even if a descriptor was changed in place."
  (let ((table (getf spec :table))
        (index (select-reader-index spec)))
    (and index
         (eql (pg-class-relfilenode table) (first nodes))
         (eql (pg-index-relfilenode index) (second nodes))
         (toast-storage-current-p table (getf spec :registered-toast) (cddr nodes)))))

(defun reusable-parameter-scan-bindings-p (bindings)
  "Limit reuse to primary frontend readers of one plain relation.
Private name caches require an accepting boundary before registration."
  (and *backend-mutex-spins* bindings (not (recovery-in-progress-p))
       (not (backend-catalog-transaction *backend*))
       (not (backend-relation-replacements *backend*))
       (not (backend-relation-name-cache *backend*))
       (not (backend-portal-routine-catalog *backend*))
       (not (prepared-routine-bindings-calls bindings))
       (not (prepared-routine-bindings-regclass-literals bindings))
       (not (prepared-routine-bindings-virtual-relation-reads bindings))
       (prepared-routine-bindings-relations bindings)
       (= 1 (hash-table-count (prepared-routine-bindings-relations bindings)))))

(defun catalog-read-token-current-p (token)
  "Test catalog identity and revocation without inspecting shared descriptors."
  (and token (eq token *catalog-read-token*)
       (eq *catalog* (sb-ext:weak-pointer-value token))))

(defun parameter-scan-registration-check (cached spec nodes simple-plan)
  "Return NIL for a stale plan, T for ordinary admission or a revocable check.
An unlocked hit reads only session state and the token. Never inspect a
shared descriptor outside the mutex. Only cache the token after a
locked post-registration check of all descriptors and physical identities."
  (let* ((bindings *prepared-routine-bindings*)
         (generation (extended-parameter-scan-generation cached))
         (reuse (and (not simple-plan) (reusable-parameter-scan-bindings-p bindings)))
         (token (and reuse (extended-parameter-scan-read-token cached))))
    (if (and (catalog-read-token-current-p token)
             (eql generation *catalog-durable-generation*)
             (equal (prepared-routine-bindings-search-path bindings) (effective-sql-search-path)))
        token
        (with-catalog-read-lock
          (unless (transaction-select-relation-held-p (getf spec :table))
            (accept-relation-catalog-changes))
          (when (and (eql generation *catalog-durable-generation*)
                     (parameter-scan-storage-current-p spec nodes)
                     (if simple-plan
                         (and (null bindings)
                              (eq (extended-parameter-scan-plan cached) (simple-scan-plan-plan simple-plan)))
                         (prepared-routine-bindings-current-p bindings)))
            (cond
              (reuse
               (unless (catalog-read-token-current-p *catalog-read-token*)
                 (setf *catalog-read-token* (sb-ext:make-weak-pointer *catalog*)))
               *catalog-read-token*)
              (t t)))))))

(defun registered-parameter-scan-current-p (cached spec nodes check)
  "Recheck plan validity after reader registration, as in CheckCachedPlan.
Only a prior full check of this scan can authorize reuse. Registration can
wait behind DDL, so read the revocable token again after publishing the
reader. A writer invalidates it even when the catalog generation survives."
  (when (eq check (extended-parameter-scan-read-token cached))
    (sb-thread:barrier (:memory))
    (when (and (catalog-read-token-current-p check)
               (eql (extended-parameter-scan-generation cached) *catalog-durable-generation*))
      (return-from registered-parameter-scan-current-p t)))
  (with-catalog-read-lock
    (and (eql (extended-parameter-scan-generation cached) *catalog-durable-generation*)
         (parameter-scan-storage-current-p spec nodes)
         (revalidate-select-relation spec (getf spec :registered-toast) (cddr nodes))
         (or (eq check t)
             (and (catalog-read-token-current-p check)
                  (setf (extended-parameter-scan-read-token cached) check))
             (prepared-routine-bindings-current-p *prepared-routine-bindings*)))))

(defun call-with-current-parameter-scan (cached function &optional simple-plan)
  "Check dependencies around fresh reader registration. Keep the shared
plan read-only because another portal may still be executing it."
  (declare (dynamic-extent function))
  (let* ((plan (extended-parameter-scan-plan cached))
         (prepared (query-plan-prepared plan))
         (relations (extended-parameter-scan-relations cached))
         (nodes (extended-parameter-scan-nodes cached))
         (spec (first relations))
         (check (and (eq (extended-parameter-scan-builder cached) #'bind-terminal-index-rescan)
                     (eq (extended-parameter-scan-bindings cached) *prepared-routine-bindings*)
                     (parameter-scan-registration-check cached spec nodes simple-plan))))
    (when check
      (register-query-readers (relation-access-set nodes))
      (when (registered-parameter-scan-current-p cached spec nodes check)
        (values (funcall function plan (getf prepared :targets)
                         (extended-parameter-scan-columns cached) relations cached)
                t)))))

(defun capture-admitted-parameter-scan (plan relations generation columns formats &optional queryid)
  "Keep the validated access path and its storage identities for the next admission."
  (make-extended-parameter-scan
   :plan plan :queryid queryid :bindings *prepared-routine-bindings*
   :relations relations :nodes (parameter-scan-reader-nodes (first relations))
   :generation generation :columns columns :formats formats
   :terminal-rescan (bind-terminal-index-rescan plan relations)))

(defun call-with-extended-select-plan (statement execution bind-p function &optional simple-cache)
  "Call FUNCTION with plan, targets, columns and registered relations.
On reuse the fifth argument is the validated scan. FUNCTION returns the
portal columns and formats. Keep the first successful binding read-only."
  (declare (dynamic-extent function))
  (let* ((ast (extended-statement-ast statement))
         (cacheable (and bind-p (or (not *statement-statistics-store*) (not (statement-track-planning-p)))
                         (not *query-plan-instrumentation-p*)
                         (not (backend-catalog-transaction *backend*))))
         (cached (and cacheable (extended-statement-parameter-scan statement))))
    (when (and cached (or (not *statement-statistics-store*) (extended-parameter-scan-queryid cached)))
      ;; Failed registration or result setup must leave a cold retry.
      (setf (extended-statement-parameter-scan statement) nil)
      (multiple-value-bind (columns reused-p) (call-with-query-execution-owner-context
                                               (extended-select-execution-owner execution)
                                               (lambda () (call-with-current-parameter-scan cached function)) t)
        (when reused-p
          (when *statement-statistics-store*
            (multiple-value-bind (store toplevel) (statement-tracking-store)
              (attach-select-observation execution ast (extended-parameter-scan-queryid cached) store toplevel)))
          (setf (extended-statement-parameter-scan statement) cached)
          (return-from call-with-extended-select-plan columns))))
    ;; ANALYZE can publish while readers run. Never label an old plan with
    ;; the generation observed after planning or snapshot acquisition.
    (with-query-execution-owner ((extended-select-execution-owner execution))
      (with-partition-plan-retry (check generation)
        (multiple-value-bind (plan targets columns simple-plan admitted)
            (prepare-observed-select-result ast execution simple-cache generation)
          ;; A validated literal can reuse the same admission checks
          ;; as Bind. The connection cache is empty until registration succeeds.
          (when admitted
            (multiple-value-bind (result reused-p)
                (call-with-current-parameter-scan admitted function simple-plan)
              (when reused-p
                (setf (car simple-cache) simple-plan (cdr simple-cache) admitted)
                (return-from call-with-extended-select-plan result))))
          (call-with-admitted-select-plan
           plan (lambda (relations)
                  (multiple-value-bind (bound-columns formats) (funcall function plan targets columns relations)
                    ;; Admission may downgrade an index scan. Never publish that plan.
                    (when (and simple-plan (eql generation *catalog-durable-generation*)
                               (eq (simple-scan-plan-index simple-plan) (select-reader-index (first relations))))
                      (setf (cdr simple-cache)
                            (capture-admitted-parameter-scan plan relations generation bound-columns formats)
                            (car simple-cache) simple-plan))
                    (when (and cacheable (reusable-parameter-scan-p ast relations (query-plan-prepared plan)))
                      (setf (extended-statement-parameter-scan statement)
                            (capture-admitted-parameter-scan plan relations generation bound-columns formats
                                                             (extended-select-execution-queryid execution))))
                    bound-columns))
           :partition-check #'check))))))

(defun extended-bind-scan-columns (statement columns codes cached)
  "Share the checked row description for default text output.
C keeps PortalSetResultFormat separate from the tuple descriptor. Here the
format setter also writes each column, so explicit codes need private copies.
Only a revalidated scan can reuse the signature checked at its first Bind."
  (cond ((null cached) (extended-check-result-signature statement columns))
        ((and (null codes) (every #'zerop (extended-parameter-scan-formats cached)))
         (return-from extended-bind-scan-columns
           (values columns (extended-parameter-scan-formats cached))))
        (t (setf columns (mapcar #'copy-result-column columns))))
  (values columns (extended-select-result-formats codes columns)))

(defun extended-initialize-select-portal (portal &key snapshot result-format-codes admitted)
  "Prepare a SELECT portal and return its result columns.
The owner retains the plan, relations and snapshot until the portal closes.
SNAPSHOT is the active simple-query snapshot. Otherwise start the snapshot
for an extended-protocol portal and validate its result against Parse.
ADMITTED carries a simple lookup that needs the general iterator after
its reader registration and RowDescription have already completed."
  (assert (or (not admitted) snapshot))
  (let* ((root-p (and snapshot (not admitted)
                      (null *query-execution-owner*) (null *plpgsql-routine*)
                      (zerop *sql-routine-call-depth*)))
         (statement (extended-portal-statement portal))
         (owner (make-extended-portal-execution-owner portal :suppress-datum-origins t
                                                             :defer-temp-p (and (null snapshot) (extended-statement-parameter-scan statement))))
         (execution (make-extended-select-execution :owner owner)))
    (with-extended-portal-initialization (portal execution)
      (if snapshot
          (query-execution-owner-pin-snapshot owner snapshot)
          (recovery-check-statement (extended-statement-ast statement)))
      (flet ((install (plan targets columns relations &optional cached)
               (setf (extended-select-execution-plan execution) plan
                     (extended-select-execution-targets execution) targets
                     (query-execution-owner-binding owner '*subquery-registered-relations*) relations)
               (when (or (not snapshot) (and root-p (fresh-partition-snapshot-p relations)))
                 ;; The outer statement still protects the planning snapshot.
                 (when snapshot
                   (release-snapshot-registration (query-execution-owner-snapshot-registration owner)))
                 (query-execution-owner-acquire-snapshot
                  owner (lambda (registration) (statement-start registration nil))))
               (unless snapshot
                 (multiple-value-bind (bound-columns formats)
                     (extended-bind-scan-columns statement columns result-format-codes cached)
                   (setf columns bound-columns
                         (extended-portal-result-columns portal) columns
                         (extended-portal-result-formats portal) formats
                         (query-execution-owner-binding owner '*select-result-formats*) formats)))
               ;; The reusable scan has one physical table and no lazy child plans
               ;; with additional tables, so retain that table directly.
               (if cached
                   (progn
                     (unless admitted
                       (setf (extended-select-execution-terminal-rescan execution)
                             (extended-parameter-scan-terminal-rescan cached)))
                     (setf (query-execution-owner-binding owner '*query-executor-tables*)
                           (list (getf (first relations) :table))))
                   (retain-query-plan-executor-tables plan relations))
               (values columns (extended-portal-result-formats portal))))
        (declare (dynamic-extent #'install))
        (if admitted
            ;; A singleton probe already described this result and holds the readers.
            (let ((plan (extended-parameter-scan-plan admitted)))
              (install plan (getf (query-plan-prepared plan) :targets)
                       (extended-parameter-scan-columns admitted)
                       (extended-parameter-scan-relations admitted) admitted))
            (call-with-extended-select-plan
             statement execution (null snapshot) #'install
             (and snapshot (not (extended-portal-sql-cursor-p portal)) (simple-scan-cache-slot (extended-statement-ast statement)))))))))

(defvar *extended-data-row-buffer-in-use-p* nil
  "Keep nested encoders from overwriting the backend buffer while a batch is pending.")

(defun extended-data-row-buffer ()
  (let ((backend (unless *extended-data-row-buffer-in-use-p* *backend*)))
    (or (and backend (backend-select-data-row-buffer backend))
        (let ((buffer (make-array +select-data-row-buffer-size+
                                  :element-type '(unsigned-byte 8))))
          (when backend
            (setf (backend-select-data-row-buffer backend) buffer))
          buffer))))

(defun send-extended-portal-row (stream row targets flush-p)
  "Send a single frame immediately, borrowing the backend buffer only
while no outer encoder owns it. Oversized fields still use streaming."
  (let ((buffer (and *backend* (not *extended-data-row-buffer-in-use-p*)
                     ;; A failed attempt would render large composites twice.
                     (loop for value across row
                           never (or (sql-array-p value) (sql-record-p value)))
                     (extended-data-row-buffer)))
        (*extended-data-row-buffer-in-use-p* t))
    (send-select-data-row stream row targets flush-p buffer)))

(defun extended-send-batched-rows (stream iterator targets &key (values-only-p t) packed-rows row-receiver)
  "Send an unbounded result, writing runs of complete small frames together.
PACKED-ROWS is the SQL row count when the iterator mixes rows and encoded runs."
  (let ((buffer nil) (count 0) (integer-text-p nil)
                     (flush-p (not (eq stream *buffered-select-stream*)))
                     (*extended-data-row-buffer-in-use-p* *extended-data-row-buffer-in-use-p*))
    (with-frontend-frame-batch (stream buffer used drain)
      (flet ((emit (row)
               (check-select-data-row-layout row targets)
               (unless buffer
                 ;; As in printtup_prepare_info, inspect the target list once.
                 (setf integer-text-p (and (every #'zerop *select-result-formats*)
                                           (every (lambda (target)
                                                    (member (getf target :type) '(:int2 :int4 :int8)))
                                                  targets))
                       buffer (extended-data-row-buffer)
                       *extended-data-row-buffer-in-use-p* t))
               (let ((end (if integer-text-p
                              (encode-integer-text-data-row row buffer used)
                              (encode-small-select-data-row row targets buffer used))))
                 (when (and (null end) (plusp used))
                   (drain nil)
                   (setf end (encode-small-select-data-row row targets buffer)))
                 (if end
                     (setf used end)
                     (send-select-data-row stream row targets nil)))))
        (loop
          (multiple-value-bind (row present) (sql-iterator-next iterator)
            (unless present
              (when (or buffer packed-rows) (drain flush-p))
              (return (values (or packed-rows count) t)))
            (cond
              ((and packed-rows (typep row 'simple-vector)
                    (= (length row) 2) (eq t (svref row 1)))
               (let ((octets (svref row 0)))
                 (check-type octets (vector (unsigned-byte 8)))
                 (when (plusp used) (drain nil))
                 ;; A spilled run may borrow the reader's frame buffer.
                 (write-frontend-frame-buffer stream octets (length octets) nil)))
              (t
               (let ((values (if values-only-p row (car row))))
                 (when row-receiver (funcall row-receiver values))
                 (let ((*select-toast-demand* nil)
                       (*select-toast-slice-plan* nil)
                       (*toast-slice-current* nil))
                   (if (zerop count)
                       (send-extended-portal-row stream values targets flush-p)
                       (emit values))))))
            (incf count)))))))

(defun send-materialized-portal-row (stream row targets)
  "Send a complete row outside the scan's TOAST demand and slice context."
  (let ((*select-toast-demand* nil)
        (*select-toast-slice-plan* nil)
        (*toast-slice-current* nil))
    (send-extended-portal-row stream row targets (not (eq stream *buffered-select-stream*)))))

(defun extended-send-portal-rows (stream iterator targets limit &key values-only-p batch-p row-receiver)
  (when (and stream batch-p (<= limit 0))
    (return-from extended-send-portal-rows
      (extended-send-batched-rows stream iterator targets
                                  :values-only-p values-only-p :row-receiver row-receiver)))
  ;; Observe EOF only through a pull allowed by LIMIT, even for a sealed store.
  (let ((count 0))
    (loop while (or (<= limit 0) (< count limit))
          do (multiple-value-bind (row present) (sql-iterator-next iterator)
               (unless present
                 (return-from extended-send-portal-rows (values count t)))
               (let ((values (if values-only-p row (car row))))
                 (when row-receiver (funcall row-receiver values))
                 (when stream
                   (send-materialized-portal-row stream values targets)))
               (incf count)))
    (values count nil)))

(defvar *scalar-fetch-receiver* nil
  "The exact row receiver that consumes a borrowed terminal projection.")

(defun try-terminal-index-result (stream plan targets relations rescan)
  "Return a count only when an unbounded wire probe consumed the entire result."
  (let ((slot (terminal-wire-column-slot (query-plan-physical plan))))
    (when (and rescan slot stream (null *before-frontend-message*))
      (flet ((probe ()
               (let ((*iterator-index-scan-domain-p* t))
                 (check-for-interrupts)
                 (multiple-value-bind (row handled) (funcall rescan relations slot t)
                   (when handled
                     (when row
                       (send-materialized-portal-row stream row targets)
                       ;; The streaming path polls again on the final pull for EOF.
                       (check-for-interrupts))
                     (if row 1 0))))))
        (declare (dynamic-extent #'probe))
        (call-with-select-index-lease-domain (query-plan-index-relfilenodes plan relations) #'probe)))))

(defun try-parameter-scan-portal (stream execution)
  "Try a fresh, unbounded wire probe before entering resumable execution."
  (let ((owner (extended-select-execution-owner execution)))
    (when (and (extended-select-execution-terminal-rescan execution)
               ;; Simple queries already have a temp owner from analysis.
               ;; Never restart a portal that has pulled a partial result.
               (null (extended-select-execution-iterator execution))
               (eq (query-execution-owner-state owner) :open))
      (call-with-query-execution-owner-context
       owner
       (lambda ()
         (try-terminal-index-result stream (extended-select-execution-plan execution)
                                    (extended-select-execution-targets execution)
                                    *subquery-registered-relations*
                                    (extended-select-execution-terminal-rescan execution)))
       t))))

(defvar *simple-select-execution* nil
  "The unsuspendable simple-query execution. Execute with count zero can also be extended.")

(defun simple-portal-range-scan (execution plan relations)
  "Require the same registered snapshot and retained table for the entire scan."
  (when (and (eq execution *simple-select-execution*) *backend* *current-snapshot*
             (null *query-plan-instrumentation-p*)
             (null (extended-select-execution-terminal-rescan execution))
             (eq *query-execution-owner* (extended-select-execution-owner execution))
             *query-executor-tables* (null (rest *query-executor-tables*))
             (eq (first *query-executor-tables*) (getf (first relations) :table)))
    (let ((registration (query-execution-owner-snapshot-registration *query-execution-owner*)))
      (when (and (snapshot-registration-active-p registration)
                 (eq (snapshot-registration-snapshot registration) *current-snapshot*)
                 (not (recovery-in-progress-p)))
        (restartable-ordered-index-scan plan relations)))))

(defun run-select-portal-slice (stream execution limit &optional row-receiver)
  "Send SELECT rows and return the count and whether the portal reached the end.
A nonpositive LIMIT requests all remaining rows. Keep the iterator in the
portal owner so a bounded Execute can resume the same plan and snapshot.
Detach active index scans before a suspended execution releases its leases.
Close the iterators before unwinding the group. A simple range can finish
inside a private prefix after it has already released its read lease."
  (let ((count 0)
        (*select-frontend-output-p* (and stream (null row-receiver)))
        (*select-routine-evaluator-cache* :empty)
        (*select-plpgsql-body-cache* :empty)
        (*select-plpgsql-template-cache* :pending)
        (*select-plpgsql-return-query-call* :empty)
        (*select-plpgsql-execute-cache* :pending)
        (*plpgsql-variable-pool* :pending)
        (*plpgsql-variable-pool-position* 0)
        (*select-stored-routine-cache* :empty)
        (*use-portal-routine-catalog* t))
    (unless execution (ereport "55000" "portal has no initialized SELECT execution"))
    (when (extended-select-execution-failed-p execution)
      (ereport "55000" "portal cannot be run"))
    (unless (extended-select-execution-at-end-p execution)
      (when (and stream (<= limit 0) (null row-receiver))
        (let ((delivered (try-parameter-scan-portal stream execution)))
          (when delivered
            (setf (extended-select-execution-at-end-p execution) t)
            (return-from run-select-portal-slice (values delivered t)))))
      (with-query-execution-owner ((extended-select-execution-owner execution))
        (let* ((plan (extended-select-execution-plan execution))
               (relations *subquery-registered-relations*)
               (targets (extended-select-execution-targets execution))
               (iterator (extended-select-execution-iterator execution))
               ;; Later unbounded FETCH can still open lazy children of
               ;; the execution that paused. Decide before taking leases.
               (*select-can-suspend-p* (or *select-can-suspend-p* (plusp limit) (not (null iterator))))
               (terminal-slot (portal-wire-column-slot (query-plan-physical plan)))
               ;; Both wire encoders consume the complete row before pulling again.
               ;; Other receivers can keep a vector beyond the current Execute.
               (*terminal-fetch-row*
                 (when (and terminal-slot
                            (if row-receiver (eq row-receiver *scalar-fetch-receiver*) stream))
                   (make-array 1))))
          (call-with-portal-index-leases
           (query-plan-index-relfilenodes plan relations)
           (and stream (null row-receiver) (null iterator) (zerop limit) terminal-slot
                (simple-portal-range-scan execution plan relations))
           (lambda ()
             (let ((batch-p (and (<= limit 0) (null iterator)))
                   (*iterator-index-scan-domain-p* t)
                   (suspend-p nil))
               (unwind-protect
                    (progn
                      (unless iterator
                        (setf iterator (make-resumable-query-plan-iterator
                                        plan relations
                                        :projected-only-p t :terminal-column-slot terminal-slot
                                        :terminal-rescan (extended-select-execution-terminal-rescan execution)
                                        :terminal-wire-p (and stream batch-p (not row-receiver)))
                              (extended-select-execution-iterator execution) iterator))
                      (multiple-value-bind (delivered at-end)
                          (extended-send-portal-rows stream iterator targets limit
                                                     :batch-p batch-p :row-receiver row-receiver
                                                     :values-only-p (not (null terminal-slot)))
                        (setf count delivered
                              (extended-select-execution-at-end-p execution) at-end)
                        (unless at-end
                          ;; Preserve spill accounting under finite temp quotas.
                          (if (effective-query-temp-file-limit *backend*)
                              (detach-select-index-scans)
                              (detach-select-index-scans
                               (effective-query-work-memory-bytes)))
                          (setf suspend-p t))))
                 (unless suspend-p
                   (sb-sys:without-interrupts
                     (unwind-protect
                          (sb-sys:with-local-interrupts
                            (unwind-protect (close-sql-iterator iterator)
                              ;; A shared CTE producer can outlive its last result reader.
                              (dolist (open (open-sql-iterators *sql-open-iterators*))
                                (close-sql-iterator open))))
                       ;; Never try to spool a cursor after its group has unwound.
                       ;; The iterator and temp owners still own any unfinished cleanup.
                       (setf *select-index-scans*
                             (delete-if #'select-index-scan-borrowed-lease-p *select-index-scans*))))
                   (setf (extended-select-execution-iterator execution) nil)))))))))
    (values count (extended-select-execution-at-end-p execution))))

(defun run-select-portal (stream portal limit &optional row-receiver finish-receiver)
  "Account the active slice and mark its own execution on failure."
  (let* ((execution (extended-select-execution-for portal))
         (observation (and execution
                           (not (extended-select-execution-at-end-p execution))
                           (extended-select-execution-observation execution))))
    (flet ((run-slice ()
             (multiple-value-prog1
                 (run-select-portal-slice stream execution limit row-receiver)
               (when finish-receiver (funcall finish-receiver)))))
      (declare (dynamic-extent #'run-slice))
      (with-portal-failure-guard
          ((when execution (setf (extended-select-execution-failed-p execution) t)))
        (if (null observation)
            (run-slice)
            (multiple-value-bind (count at-end)
                (call-with-statement-execution-slice observation #'run-slice)
              (incf (statement-observation-rows observation) count)
              (values count at-end)))))))

(defun suspend-extended-portal (stream)
  "Report suspension and retain the current extended-query statement deadline."
  (setf *extended-execute-keep-deadline-p* t)
  (write-message stream #\s #())
  nil)

(defun execute-select-portal (stream portal limit)
  (multiple-value-bind (count at-end) (run-select-portal stream portal limit)
    (if at-end
        (progn
          (let ((execution (extended-select-execution-for portal)))
            (when execution
              (finish-statement-observation
               (extended-select-execution-observation execution) :success)))
          (send-command-complete stream "SELECT" count)
          t)
        (suspend-extended-portal stream))))

(defun validate-declare-cursor-options (ast)
  (let ((options (getf ast :options)))
    (when (and (member :scroll options) (member :no-scroll options))
      (ereport "42P11" "cannot specify both SCROLL and NO SCROLL"))
    (when (and (member :asensitive options) (member :insensitive options))
      (ereport "42P11" "cannot specify both ASENSITIVE and INSENSITIVE"))))

(defun cursor-plan-default-scroll-p (query plan relations)
  "Follow PostgreSQL's backward-scan test for the corresponding plan shapes."
  (labels ((backward-p (node)
             (case (first node)
               ((:seq-scan :index-scan :index-only-scan :cte-scan :sort :top-n) t)
               ((:project :filter :limit :with-ctes) (backward-p (third node)))
               (:subquery-scan
                (or (getf (physical-scan-relation node relations) :default-scroll-scan)
                    (backward-p (fourth node))))
               (:append (every (lambda (arm) (backward-p (second arm))) (second node))))))
    ;; PostgreSQL has a native ValuesScan. Pg-lisp represents its multi-row
    ;; VALUES with an append of Result nodes that would otherwise fail this test.
    (or (getf query :values-rows) (backward-p (query-plan-physical plan)))))

(defun exec-declare-cursor (stream ast)
  "Register a transaction-scoped SQL cursor in the protocol portal namespace."
  (validate-declare-cursor-options ast)
  (unless (or (getf ast :hold-p) (backend-explicit *backend*)
              (and (backend-implicit-query-block *backend*)
                   (not (and *extended-query-state*
                             (extended-query-state-implicit-p *extended-query-state*)))))
    (ereport "25P01" "DECLARE CURSOR can only be used in transaction blocks"))
  (let* ((state (or *extended-query-state* (extended-query-state-for-backend *backend*)))
         (name (getf ast :name))
         (portals (extended-query-state-portals state))
         (portal (make-extended-portal
                  :statement (make-extended-statement :ast (getf ast :query)
                                                      :types *query-parameter-types*
                                                      :coercions *prepared-coercions*)
                  :values *query-parameter-values* :returns-rows-p t :sql-cursor-p t
                  :hold-p (getf ast :hold-p) :scroll-p (member :scroll (getf ast :options))))
         (registered-p nil))
    (when (gethash name portals)
      (ereport "42P03" "cursor \"~a\" already exists" name))
    (unwind-protect
         (progn
           (setf (extended-portal-result-columns portal)
                 (extended-initialize-select-portal portal :snapshot *current-snapshot*))
           (when (member :binary (getf ast :options))
             (let* ((formats (extended-select-result-formats '(1) (extended-portal-result-columns portal)))
                    (owner (extended-select-execution-owner (extended-select-execution-for portal))))
               (setf (extended-portal-result-formats portal) formats
                     (query-execution-owner-binding owner '*select-result-formats*) formats)))
           (unless (some (lambda (option) (member option '(:scroll :no-scroll))) (getf ast :options))
             (let* ((execution (extended-select-execution-for portal))
                    (owner (extended-select-execution-owner execution)))
               (setf (extended-portal-scroll-p portal)
                     (cursor-plan-default-scroll-p
                      (getf ast :query) (extended-select-execution-plan execution)
                      (query-execution-owner-binding owner '*subquery-registered-relations*)))))
           (unless (or (extended-portal-hold-p portal) (extended-portal-scroll-p portal))
             (let* ((execution (extended-select-execution-for portal))
                    (owner (extended-select-execution-owner execution))
                    (demand (simple-select-wire-text-demand
                             (query-plan-physical (extended-select-execution-plan execution))
                             (query-execution-owner-binding owner '*subquery-registered-relations*))))
               (when demand
                 (setf (query-execution-owner-binding owner '*select-wire-text-demand*) demand))))
           (when (extended-portal-scroll-p portal)
             (let* ((owner (extended-select-execution-owner (extended-select-execution-for portal)))
                    (spool (make-query-row-spool (effective-query-work-memory-bytes) nil t)))
               (query-execution-owner-add-cleanup owner (lambda () (close-query-row-spool spool)))
               (setf (extended-portal-scroll-spool portal) spool)))
           (sb-sys:without-interrupts
             (setf (gethash name portals) portal
                   registered-p t)))
      (unless registered-p (extended-close-portal portal)))
    (send-command-complete stream "DECLARE CURSOR")))

(defvar *extended-fetch-portal* nil
  "The protocol portal executing a SQL FETCH, with per-command result formats.")

(defun find-sql-cursor (name)
  (let* ((state (or *extended-query-state* (extended-query-state-for-backend *backend*)))
         (portal (gethash name (extended-query-state-portals state))))
    (unless (and portal (extended-portal-sql-cursor-p portal))
      (ereport "34000" "cursor \"~a\" does not exist" name))
    portal))

(defun mark-sql-cursor-failed (portal)
  (setf (extended-portal-fetch-failed-p portal) t)
  (let ((execution (extended-select-execution-for portal)))
    (when execution (setf (extended-select-execution-failed-p execution) t))))

(defun reject-backward-cursor-scan (portal)
  (mark-sql-cursor-failed portal)
  (ereport "55000" "cursor can only scan forward"))

(defun run-sql-cursor-slice (stream portal limit formats &optional row-receiver finish-receiver)
  "Run a cursor slice with FETCH's output formats, restoring the cursor default."
  (let* ((execution (extended-select-execution-for portal))
         (owner (extended-select-execution-owner execution))
         (already-at-end (extended-select-execution-at-end-p execution))
         (previous-formats (query-execution-owner-binding owner '*select-result-formats*)))
    (unwind-protect
         (with-portal-failure-guard ((mark-sql-cursor-failed portal))
           (setf (query-execution-owner-binding owner '*select-result-formats*) formats)
           (multiple-value-bind (rows at-end)
               (run-select-portal stream portal limit row-receiver finish-receiver)
             (setf (extended-portal-cursor-on-row-p portal) (and (plusp rows) (not at-end)))
             (unless (or (extended-portal-scroll-spool portal) already-at-end)
               (incf (extended-portal-cursor-position portal) (+ rows (if at-end 1 0))))
             (when at-end
               (finish-statement-observation (extended-select-execution-observation execution) :success))
             rows))
      (setf (query-execution-owner-binding owner '*select-result-formats*) previous-formats))))

(defun scroll-cursor-bounds (position direction count total)
  "Return one-based endpoints, with zero and NIL denoting the two boundaries."
  (case direction
    (:absolute
     (let ((target (if (minusp count) (+ total count 1) count)))
       (values target target 1)))
    (:relative (let ((target (+ position count))) (values target target 1)))
    (otherwise
     (let ((step (if (eq direction :forward) 1 -1)))
       (cond ((eq count :all) (values (+ position step) (when (minusp step) 0) step))
             ((zerop count) (values position position 1))
             (t (let ((actual-step (if (minusp count) (- step) step)))
                  (values (+ position actual-step) (+ position (* step count)) actual-step))))))))

(defun emit-cached-cursor-rows (stream owner spool targets formats start end row-receiver)
  "Deliver a cached range under its storage owner and the caller's wire formats."
  (when (or stream row-receiver)
    (call-with-query-execution-owner
     owner
     (lambda ()
       (let ((*select-result-formats* formats))
         (map-query-scroll-spool-range
          spool start end
          (lambda (row)
            (when row-receiver (funcall row-receiver row))
            (when stream
              (send-extended-portal-row stream row targets t)))))))))

(defun run-scroll-cursor-fetch (stream portal direction count formats row-receiver)
  "Fill and emit a range, accounting for rows consumed before a forward-only hold."
  (let* ((execution (extended-select-execution-for portal))
         (owner (or (extended-portal-hold-owner portal) (extended-select-execution-owner execution)))
         (targets (or (extended-portal-hold-targets portal)
                      (and execution (extended-select-execution-targets execution))))
         (spool (extended-portal-scroll-spool portal))
         (position (extended-portal-cursor-position portal))
         (offset (extended-portal-hold-row-offset portal)))
    (flet ((fill-through (end)
             (let ((cached (query-row-spool-count spool)))
               (when (and execution (not (extended-select-execution-at-end-p execution))
                          (or (null end) (> end cached)))
                 (run-sql-cursor-slice nil portal (if end (- end cached) 0) formats
                                       (lambda (row) (query-row-spool-append spool row)))))))
      (when (and (eq direction :absolute) (minusp count)) (fill-through nil))
      (multiple-value-bind (start end step)
          (scroll-cursor-bounds position direction count (+ offset (query-row-spool-count spool)))
        (when (plusp step) (fill-through end))
        (let* ((total (+ offset (query-row-spool-count spool)))
               (target (or end (1+ total)))
               (low (max (1+ offset) (if (plusp step) start target)))
               (high (min total (if (plusp step) target start))))
          (when (<= low high)
            (emit-cached-cursor-rows
             stream owner spool targets formats
             (- (if (plusp step) low high) offset 1)
             (- (if (plusp step) high low) offset 1) row-receiver))
          (setf (extended-portal-cursor-position portal) (min (1+ total) (max 0 target)))
          (max 0 (1+ (- high low))))))))

(defun check-forward-cursor-absolute (portal count formats)
  "Permit forward absolute positions and the no-op rewind at the initial position."
  (let ((position (extended-portal-cursor-position portal)))
    (when (minusp count)
      ;; PostgreSQL consumes the remaining rows before attempting the backward fetch.
      (if (extended-portal-scroll-spool portal)
          (run-scroll-cursor-fetch nil portal :forward :all formats nil)
          (run-sql-cursor-slice nil portal 0 formats)))
    (unless (or (> count position) (and (zerop count) (zerop position)))
      (reject-backward-cursor-scan portal))))

(defun cached-cursor-on-row-p (portal)
  (<= 1 (extended-portal-cursor-position portal)
      (+ (extended-portal-hold-row-offset portal)
         (query-row-spool-count (extended-portal-scroll-spool portal)))))

(defun exec-fetch-cursor (stream ast &optional row-receiver finish-receiver)
  "Fetch or move forward through a SQL cursor's retained SELECT execution."
  (let* ((portal (find-sql-cursor (getf ast :name)))
         (direction (getf ast :direction))
         (count (getf ast :count))
         (move-p (eq (getf ast :type) :move-cursor))
         (columns (extended-portal-result-columns portal))
         (formats (if *extended-fetch-portal*
                      (extended-portal-result-formats *extended-fetch-portal*)
                      (extended-portal-result-formats portal))))
    (when (or (extended-portal-fetch-failed-p portal)
              (let ((execution (extended-select-execution-for portal)))
                (and execution (extended-select-execution-failed-p execution))))
      (ereport "55000" "cursor ~s cannot be run" (getf ast :name)))
    (when *extended-fetch-portal*
      (extended-check-result-signature (extended-portal-statement *extended-fetch-portal*) columns))
    (when (and (eq direction :absolute) (not (extended-portal-scroll-p portal)))
      (check-forward-cursor-absolute portal count formats))
    (when (extended-portal-scroll-spool portal)
      (unless (extended-portal-scroll-p portal)
        (unless (or (and (member direction '(:forward :relative))
                         (or (eq count :all) (not (minusp count))))
                    (and (eq direction :backward) (integerp count) (<= count 0))
                    (eq direction :absolute))
          (reject-backward-cursor-scan portal))
        (when (and (eql count 0) (not move-p) (cached-cursor-on-row-p portal))
          (reject-backward-cursor-scan portal)))
      (unless (or move-p *extended-fetch-portal*)
        (send-row-description stream columns))
      (let ((delivered
              (if (and move-p (eql count 0) (not (eq direction :absolute))
                       (not (extended-portal-scroll-p portal)))
                  (if (cached-cursor-on-row-p portal) 1 0)
                  (handler-case
                      (multiple-value-prog1
                          (run-scroll-cursor-fetch (unless move-p stream) portal direction count formats row-receiver)
                        (when finish-receiver (funcall finish-receiver)))
                    (error (condition)
                      (mark-sql-cursor-failed portal)
                      (error condition))))))
        (when stream
          (send-command-complete stream (if move-p "MOVE" "FETCH") delivered))
        (return-from exec-fetch-cursor delivered)))
    (case direction
      (:absolute
       (when (plusp count)
         (let ((skip (- count (extended-portal-cursor-position portal) 1)))
           (when (plusp skip)
             (run-sql-cursor-slice nil portal skip formats))))
       (setf direction :forward count (min 1 count)))
      (:backward
       (when (and (integerp count) (<= count 0))
         (setf count (- count) direction :forward)))
      (:relative
       (when (and (integerp count) (not (minusp count)))
         (when (> count 1)
           (run-sql-cursor-slice nil portal (1- count) formats))
         (setf count (min 1 count) direction :forward))))
    (unless (and (eq direction :forward)
                 (or (eq count :all) (not (minusp count))))
      (reject-backward-cursor-scan portal))
    (when (and (eql count 0) (not move-p) (extended-portal-cursor-on-row-p portal))
      (reject-backward-cursor-scan portal))
    (unless (or move-p *extended-fetch-portal*)
      (send-row-description stream columns))
    (let ((delivered (if (eql count 0)
                         (if (extended-portal-cursor-on-row-p portal) 1 0)
                         (run-sql-cursor-slice (unless move-p stream) portal
                                               (if (eq count :all) 0 count) formats
                                               row-receiver finish-receiver))))
      (when stream
        (send-command-complete stream (if move-p "MOVE" "FETCH") delivered))
      delivered)))

(defun exec-deallocate (stream ast)
  "Remove session statement names while retaining portals already bound to them."
  (let* ((state (extended-query-state-for-backend *backend*))
         (statements (extended-query-state-statements state))
         (name (getf ast :name)))
    (if name
        (unless (remhash name statements)
          (ereport "26000" "prepared statement \"~a\" does not exist" name))
        (sb-sys:without-interrupts
          (let ((unnamed (gethash "" statements)))
            (clrhash statements)
            (when unnamed (setf (gethash "" statements) unnamed)))))
    (send-command-complete stream (if name "DEALLOCATE" "DEALLOCATE ALL"))))

(defun exec-close-cursor (stream ast)
  (let* ((state (or *extended-query-state* (extended-query-state-for-backend *backend*)))
         (name (getf ast :name))
         (portals (extended-query-state-portals state)))
    (if name
        (progn
          (unless (gethash name portals) (ereport "34000" "cursor \"~a\" does not exist" name))
          (extended-drop-portal state name))
        (dolist (portal-name (loop for key being the hash-keys of portals
                                   collect key))
          (extended-drop-portal state portal-name)))
    (send-command-complete stream (if name "CLOSE CURSOR" "CLOSE CURSOR ALL"))))

(defun try-simple-index-result (stream ast cache)
  "Use the active statement snapshot for a cached, unsuspendable literal lookup.
No iterator or spill state can escape this call. If multiple visible rows
require a streaming scan, hand the admitted plan and key to a transient portal
without repeating admission or sending a second description."
  (let* ((admitted (cdr cache))
         (rescan (and admitted (extended-parameter-scan-terminal-rescan admitted))))
    (when (and rescan stream *current-snapshot* (not *query-execution-owner*)
               (not *before-frontend-message*) (not *statement-statistics-store*)
               (simple-scan-eligible-p cache)
               (terminal-wire-column-slot (query-plan-physical (extended-parameter-scan-plan admitted))))
      (retry-pending-query-temp-cleanup)
      (multiple-value-bind (plan targets columns simple scan)
          (match-simple-scan-template (simple-statement-syntax ast) cache *catalog-durable-generation*)
        (declare (ignore targets columns))
        (when plan
          (multiple-value-bind (count current)
              (call-with-current-parameter-scan
               scan
               (lambda (plan targets columns relations cached)
                 (declare (ignore cached))
                 (send-row-description stream columns)
                 (try-terminal-index-result stream plan targets relations rescan))
               simple)
            (when current
              (setf (car cache) simple (cdr cache) scan)
              (values count scan))))))))

(defun exec-select (stream ast)
  "Run a simple query to completion, opening a portal only for general execution."
  (let ((*query-parameter-values* nil) (*query-parameter-types* nil)
                                       (*select-result-formats* nil) (*select-frontend-output-p* t))
    (multiple-value-bind (count admitted) (try-simple-index-result stream ast (simple-scan-cache-slot ast))
      (when count (return-from exec-select (send-command-complete stream "SELECT" count)))
      (let ((portal (make-extended-portal :statement (make-extended-statement :ast ast :types (and admitted *query-parameter-types*))
                                          :values (and admitted *query-parameter-values*)))
            (original-fatal nil))
        (unwind-protect
             (handler-case
                 (progn
                   (let ((columns (extended-initialize-select-portal portal :snapshot *current-snapshot* :admitted admitted)))
                     (unless admitted (send-row-description stream columns)))
                   (let ((*simple-select-execution*
                           (and (null *query-execution-owner*) (null *plpgsql-routine*)
                                (zerop *sql-routine-call-depth*) (null admitted)
                                (extended-select-execution-for portal))))
                     (setf count (run-select-portal stream portal 0))))
               (pg-error (condition)
                 (when (fatal-error-p condition) (setf original-fatal condition))
                 (error condition)))
          (handler-case
              (unless (or (extended-close-portal portal) (null count))
                (ereport "58030" "portal cleanup remains incomplete"))
            (error (condition)
              (error (or original-fatal condition)))))
        (send-command-complete stream "SELECT" count)))))

(defun extended-initialize-dml-portal (portal result-format-codes)
  (let* ((statement (extended-portal-statement portal))
         (owner (make-extended-portal-execution-owner portal))
         (execution (make-extended-dml-execution :owner owner)))
    (with-extended-portal-initialization (portal execution)
      (with-query-execution-owner (owner)
        (unless (recovery-in-progress-p)
          (prepare-xid-wraparound-for-statement *backend*))
        ;; Disallow isolation changes after Bind has admitted the query.
        (setf (backend-first-snapshot-set *backend*) t)
        (multiple-value-bind (store toplevel) (statement-tracking-store)
          (with-dml-plan-retry
            (multiple-value-bind (prepared observation queryid)
                (prepare-observed-dml (extended-statement-ast statement) store toplevel)
              (let* ((targets (getf prepared :returning))
                     (columns (when (extended-portal-returns-rows-p portal)
                                (extended-check-result-signature
                                 statement (mapcar #'target->result-column targets))))
                     (formats (when columns (extended-select-result-formats result-format-codes columns))))
                ;; Admission checks the advertised signature. Install it in
                ;; this owner's bindings before validating the candidate.
                (setf *select-expected-result-columns* columns
                      *select-result-formats* formats)
                (setf (extended-dml-execution-prepared execution)
                      (bind-dml-portal-relations prepared (get-current-reader-xid))
                      (extended-dml-execution-targets execution) targets
                      (extended-dml-execution-observation execution) observation
                      (extended-dml-execution-queryid execution) queryid)
                (when columns
                  (setf (extended-portal-result-columns portal) columns
                        (extended-portal-result-formats portal) formats))))))))))

(defun extended-materialize-dml-portal (stream portal execution)
  ;; Run mutations once and retain a sealed result for later pulls. The receiver
  ;; pins the statement snapshot while its original registration is still live;
  ;; spool adoption and publication wait until statement execution returns.
  (let ((owner (extended-dml-execution-owner execution))
        (resource nil)
        (closer #'close-query-row-spool)
        (received nil)
        (targets nil)
        (complete nil)
        (original-fatal nil))
    (unwind-protect
         (handler-case
             (progn
               (call-with-query-execution-owner
                owner
                (lambda ()
                  ;; The closer owns a mutable resource cell before any acquisition.
                  ;; Terminal invalidation may discard every runtime slot independently.
                  (query-execution-owner-add-cleanup
                   owner (lambda () (when resource (funcall closer resource))))
                  (sb-sys:without-interrupts
                    (setf resource (make-query-row-spool)
                          (extended-dml-execution-spool execution) resource
                          *dml-returning-spool* resource))
                  (let* ((statement (extended-portal-statement portal))
                         (*statement-command-start-advance-p* nil)
                         (*dml-bound-preparation*
                           (cons (extended-statement-ast statement)
                                 (extended-dml-execution-prepared execution)))
                         (*dml-returning-receiver*
                           (lambda (spool result-targets result-tag count)
                             (declare (ignore result-tag count))
                             (when (or received (not (eq spool resource)))
                               (error "unexpected deferred RETURNING receiver"))
                             ;; Copy/register while the active statement token still pins
                             ;; this snapshot. Publication waits for the outer unwind.
                             (query-execution-owner-pin-snapshot owner *current-snapshot*)
                             (setf received t targets result-targets))))
                    (execute-statement stream (extended-statement-ast statement)))
                  (unless received (error "RETURNING execution did not produce a sealed spool"))
                  (sb-sys:without-interrupts
                    (let ((store (adopt-sealed-query-row-spool resource)))
                      (setf resource store
                            closer #'close-query-replay-store
                            (extended-dml-execution-store execution) store
                            (extended-dml-execution-spool execution) nil
                            *dml-returning-spool* nil)
                      (setf (extended-dml-execution-iterator execution)
                            (make-query-replay-reader store)
                            (extended-dml-execution-targets execution) targets
                            (extended-dml-execution-ready-p execution) t)))))
               (setf complete t))
           (pg-error (condition)
             (when (fatal-error-p condition) (setf original-fatal condition))
             (error condition)))
      (sb-sys:without-interrupts
        (unless complete
          ;; Publish failure before another interrupt can preempt cleanup.
          ;; If cleanup also signals FATAL, preserve an original FATAL.
          (setf (extended-dml-execution-failed-p execution) t)
          (flet ((report-cleanup (condition)
                   (handler-case
                       (format *error-output* "~&incomplete RETURNING cleanup: ~a~%" condition)
                     (error (failure)
                       (when (fatal-error-p failure) (error (or original-fatal failure))))
                     (sb-ext:timeout () nil))))
            (handler-case
                (multiple-value-bind (closed failures)
                    (sb-sys:with-local-interrupts (extended-close-portal portal t))
                  (unless closed (report-cleanup failures)))
              (error (condition)
                (if (fatal-error-p condition)
                    (error (or original-fatal condition))
                    (report-cleanup condition)))
              (sb-ext:timeout (condition) (report-cleanup condition))))))))
  (values))

(defun call-with-extended-dml-observation (execution function)
  "Measure one mutation run, retaining only its query identity afterward."
  (declare (dynamic-extent function))
  (let ((*dml-statement-observation* (extended-dml-execution-observation execution)))
    (multiple-value-prog1 (call-with-statement-execution-slice *dml-statement-observation* function)
      (finish-statement-observation *dml-statement-observation* :success)
      (setf (extended-dml-execution-observation execution) nil))))

(defun extended-execute-dml-portal (stream portal limit)
  ;; The first Execute materializes the statement; subsequent calls only read
  ;; its store. As with SELECT, an exact row limit suspends without an EOF probe.
  (let ((execution (extended-dml-execution-for portal))
        (count 0))
    (unless execution (ereport "55000" "portal has no initialized RETURNING execution"))
    (when (extended-dml-execution-failed-p execution)
      (ereport "55000" "portal cannot be run"))
    (handler-case
        (progn
          (unless (extended-dml-execution-ready-p execution)
            (call-with-extended-dml-observation
             execution (lambda () (extended-materialize-dml-portal stream portal execution))))
          (unless (extended-dml-execution-at-end-p execution)
            (call-with-query-execution-owner
             (extended-dml-execution-owner execution)
             (lambda ()
               (multiple-value-bind (delivered at-end)
                   (extended-send-portal-rows
                    stream (extended-dml-execution-iterator execution)
                    (extended-dml-execution-targets execution) limit :values-only-p t)
                 (setf count delivered
                       (extended-dml-execution-at-end-p execution) at-end)))))
          (if (extended-dml-execution-at-end-p execution)
              (progn
                (send-command-complete
                 stream
                 (ecase (getf (extended-statement-ast (extended-portal-statement portal)) :type)
                   (:insert "INSERT 0")
                   (:update "UPDATE")
                   (:delete "DELETE")
                   (:merge "MERGE"))
                 count)
                t)
              (suspend-extended-portal stream)))
      (error (condition)
        (setf (extended-dml-execution-failed-p execution) t)
        (error condition)))))

(defun materialize-holdable-cursor (portal execution)
  "Retain all scrollable rows or only unread forward rows before releasing the live SELECT."
  (let* ((owner (make-extended-portal-execution-owner portal :suppress-datum-origins t))
         (source (extended-portal-scroll-spool portal))
         (position (extended-portal-cursor-position portal))
         (row-offset (if (extended-portal-scroll-p portal) 0
                         (- position (if (extended-select-execution-at-end-p execution) 1 0))))
         (source-owner (extended-select-execution-owner execution))
         (targets (extended-select-execution-targets execution))
         (spool nil) (temp-owner nil))
    (setf (extended-portal-hold-owner portal) owner)
    (call-with-query-execution-owner
     owner
     (lambda ()
       (query-execution-owner-add-cleanup owner (lambda () (when spool (close-query-row-spool spool))))
       (setf spool (make-query-row-spool (effective-query-work-memory-bytes) nil t)
             temp-owner *query-temp-cleanup-owner*)))
    (flet ((append-row (row)
             (query-row-spool-append spool row #'query-row-spool-spill temp-owner)))
      (let ((cached (if source (query-row-spool-count source) 0)))
        (when (plusp cached)
          (call-with-query-execution-owner
           source-owner (lambda () (map-query-scroll-spool-range source 0 (1- cached) #'append-row)))))
      (unless (extended-select-execution-at-end-p execution)
        (run-sql-cursor-slice nil portal 0 (extended-portal-result-formats portal) #'append-row)))
    (call-with-query-execution-owner owner (lambda () (query-row-spool-seal spool)))
    (unless (close-extended-select-execution portal nil nil)
      (ereport "58030" "cursor cleanup remains incomplete"))
    (setf (extended-portal-scroll-spool portal) spool
          (extended-portal-cursor-position portal) position
          (extended-portal-hold-row-offset portal) row-offset
          (extended-portal-hold-targets portal) targets)))

(defun prepare-extended-holdable-portals (backend)
  (let ((state (backend-extended-query-state backend)))
    (when state
      (loop for portal being the hash-values of (extended-query-state-portals state)
            for execution = (extended-select-execution-for portal)
            when (and (extended-portal-hold-p portal) execution
                      (not (extended-select-execution-failed-p execution)))
              do (materialize-holdable-cursor portal execution)))))

(defun publish-extended-held-portals (backend)
  (let ((state (backend-extended-query-state backend)))
    (when state
      (loop for portal being the hash-values of (extended-query-state-portals state)
            for owner = (extended-portal-hold-owner portal)
            when (and owner (not (extended-portal-held-p portal)))
              do (mark-query-execution-owner-data-only owner)
                 (setf (extended-portal-held-p portal) t)))))

(defun extended-portal-retainable-owner (portal)
  "Return a live owner whose portal can survive unrelated subtransaction failure."
  (or (let ((select (extended-select-execution-for portal)))
        (when (and select (not (extended-select-execution-failed-p select)))
          (extended-select-execution-owner select)))
      (let ((dml (extended-dml-execution-for portal)))
        (when (and dml (not (extended-dml-execution-failed-p dml)))
          (extended-dml-execution-owner dml)))
      (unless (extended-portal-fetch-failed-p portal)
        (extended-portal-fetch-owner portal))))

(defun extended-clear-portals-for-backend (backend &key discard-observations-p retain-pending-hold-p)
  (when backend
    (let* ((state (or (backend-extended-query-state backend)
                      (and (eq backend *backend*) *extended-query-state*)))
           (portals (when state
                      (loop for portal being the hash-values of
                                                             (extended-query-state-portals state) collect portal)))
           (checkpoint (and *preserve-failed-extended-portals*
                            (first (backend-savepoints backend))))
           (retained
             (loop for portal in portals
                   when (or (and (eq backend *backend*) (eq portal *preserved-procedural-wire-portal*))
                            (extended-portal-held-p portal)
                            (and retain-pending-hold-p (extended-portal-hold-owner portal))
                            (and checkpoint
                                 (member portal (backend-savepoint-portal-checkpoint checkpoint) :test #'eq)
                                 (or (extended-portal-show-rows portal)
                                     (extended-portal-explain-output portal)
                                     (extended-portal-retainable-owner portal))))
                     collect portal))
           (owners
             (loop for portal in retained
                   for owner = (or (extended-portal-hold-owner portal)
                                   (extended-portal-retainable-owner portal))
                   when owner collect owner))
           (fatal nil))
      (when state
        (unless *preserve-failed-extended-portals*
          (maphash (lambda (name portal)
                     (unless (member portal retained :test #'eq)
                       (remhash name (extended-query-state-portals state))))
                   (extended-query-state-portals state)))
        (setf (extended-query-state-executed-in-cycle-p state) nil))
      (dolist (portal portals)
        (unless (member portal retained :test #'eq)
          (handler-case (extended-close-portal portal *preserve-failed-extended-portals* discard-observations-p)
            (pg-error (condition)
              (when (and (fatal-error-p condition) (null fatal)) (setf fatal condition))))))
      (let ((pending
              (handler-case (close-query-execution-owners-for-backend backend owners)
                (pg-error (condition)
                  (when (and (fatal-error-p condition) (null fatal)) (setf fatal condition))
                  (query-execution-owners-for-backend backend owners)))))
        (when fatal (error fatal))
        pending))))

(defun forget-extended-query-state (backend)
  (when backend
    (clear-backend-command-id-used backend)
    (let ((state (backend-extended-query-state backend)))
      ;; No frontend execution can resume after this terminal boundary.
      (when state
        (loop for portal being the hash-values of (extended-query-state-portals state)
              for execution = (extended-portal-execution portal)
              do (etypecase execution
                   (null)
                   (extended-select-execution
                    (setf (extended-select-execution-failed-p execution) t
                          (extended-select-execution-plan execution) nil
                          (extended-select-execution-targets execution) nil
                          (extended-select-execution-iterator execution) nil))
                   (extended-dml-execution
                    (invalidate-extended-dml-execution execution))))
        (clrhash (extended-query-state-portals state)))
      (retire-query-execution-owners-for-backend backend)
      (setf (backend-extended-query-state backend) nil)))
  (values))

(defun extended-read-cstring (payload position)
  "Unnamed portals and statements need no UTF-8 conversion."
  (if (and (< position (length payload)) (zerop (aref payload position)))
      (values "" (1+ position))
      (pg-client-cstring payload position)))

(defun extended-type-from-oid (oid)
  (or (sql-type-from-oid oid)
      (ereport "0A000" "unsupported parameter type OID ~a" oid)))

(defun call-with-parsed-extended-frame (type payload receive)
  "Validate the complete frame before calling RECEIVE with a temporary operation list.
SBCL stack-allocates only the inline &REST list spine. RECEIVE may retain fields."
  (let ((position 0) (length (length payload)))
    (labels ((need (n) (unless (<= (+ position n) length) (malformed-protocol-message "truncated extended query message")))
             (u16 () (need 2) (prog1 (bytes-to-u16 payload position) (incf position 2)))
             (u32 () (need 4) (prog1 (bytes-to-u32 payload position) (incf position 4)))
             (cstring () (multiple-value-bind (value next) (extended-read-cstring payload position)
                           (setf position next) value))
             (finish (&rest operation)
               (declare (dynamic-extent operation))
               (unless (= position length)
                 (malformed-protocol-message "extended query message has trailing bytes"))
               (funcall receive operation)))
      (declare (inline finish))
      (case type
        (#\P (let* ((name (cstring)) (query (cstring)) (count (u16))
                                     (oids (loop repeat count collect (u32))))
               (finish :parse name query oids)))
        (#\B (let* ((portal (cstring)) (statement (cstring))
                                       (formats (loop repeat (u16) collect (u16)))
                                       (values (loop repeat (u16)
                                                     collect (let ((size (u32)))
                                                               (if (= size #xffffffff) nil
                                                                   (progn (need size)
                                                                          (prog1 (cons position size) (incf position size)))))))
                                       (results (loop repeat (u16) collect (u16))))
               (finish :bind portal statement formats values results)))
        (#\E (let ((portal (cstring)) (limit (let ((value (u32))) (if (logbitp 31 value) (- value #x100000000) value))))
               (finish :execute portal limit)))
        ((#\C #\D) (need 1) (let ((kind (code-char (aref payload position))))
                              (incf position)
                              (let ((name (cstring)))
                                (finish (if (char= type #\C) :close :describe) kind name))))
        (#\S (finish :sync))
        (#\H (finish :flush))
        (otherwise (ereport "0A000" "unsupported extended query message"))))))

(defun extended-select-result-columns (ast &optional register-p)
  "Plan result columns and optionally retain relation readers for the transaction."
  (let ((*inline-from-sql-set-routines-p* nil)
        (*use-portal-routine-catalog* t))
    (with-partition-plan-retry (check)
      (multiple-value-bind (plan targets columns) (prepare-select-result ast)
        (declare (ignore targets))
        (let ((relations (getf (query-plan-prepared plan) :relations)))
          (when (and register-p relations)
            (with-registered-select-relations (registered relations #'check)
              (declare (ignore registered)))))
        columns))))

(defun extended-statement-returns-rows-p (statement)
  (let ((ast (extended-statement-ast statement)))
    (or (member (getf ast :type) '(:select :fetch-cursor :show :explain))
        (and (eq (getf ast :type) :call) (extended-statement-result-signature statement))
        (not (null (getf ast :returning))))))

(defun extended-statement-result-columns (ast &optional register-p bound-call)
  ;; Prepare DML even without RETURNING so Parse validates the statement. For
  ;; RETURNING, derive result columns through the same analysis used by execution.
  (when (extended-catalog-ddl-p ast)
    (return-from extended-statement-result-columns nil))
  (case (getf ast :type)
    (:select (extended-select-result-columns ast register-p))
    (:explain
     (extended-select-result-columns (getf ast :statement) register-p)
     (list (explain-result-column ast)))
    (:show
     (let ((name (string-downcase (getf ast :name))))
       (unless (string= name "all") (sql-setting-value name))
       (show-result-columns name)))
    (:fetch-cursor
     (loop for column in (extended-portal-result-columns (find-sql-cursor (getf ast :name)))
           for copy = (copy-result-column column)
           do (setf (result-column-format copy) 0)
           collect copy))
    (:declare-cursor
     (validate-declare-cursor-options ast)
     (extended-select-result-columns (getf ast :query) register-p)
     nil)
    (:call
     (mapcar #'target->result-column
             (procedure-result-targets (getf (cdddr (or bound-call (prepare-call-statement ast))) :fields))))
    ((:do :move-cursor :deallocate :set :reset) nil)
    (:copy-from (copy-from-target ast) nil)
    (otherwise
     (mapcar #'target->result-column (getf (prepare-dml-subqueries ast) :returning)))))

(defun extended-result-signature (columns)
  "Match C equalRowTypes for supported scalar result attributes."
  (mapcar (lambda (column) (list (result-column-name column)
                                 (result-column-type-oid column)
                                 (result-column-typmod column)))
          columns))

(defun extended-check-result-signature (statement columns)
  (unless (equal (extended-statement-result-signature statement)
                 (extended-result-signature columns))
    (ereport "0A000" "cached plan must not change result type"))
  columns)

(defun extended-binary-type-p (type)
  (let ((element (sql-array-element-type type)))
    (if element
        (or (eq type :aclitem-array) (extended-binary-type-p element))
        (member type '(:bool :int2 :int2vector :oidvector :int4 :int8 :float4 :float8 :date :time :timetz
                       :timestamp :timestamptz :interval :bit :varbit :pg-lsn :oid8 :xid8 :xid :oid
                       :regclass :regtype :regnamespace :regcollation :regproc :regprocedure :regoperator :uuid :name :char :text
                       :varchar :cstring :bytea :json :jsonb :numeric :inet :record :void)))))

(defun extended-binary-output-type-p (type)
  "Include types whose output is available despite restricted input."
  (or (eq type :pg-node-tree) (extended-binary-type-p type)))

(defun extended-binary-numeric-output (value)
  "Produce numeric_send's network-order base-10000 representation."
  (let ((special (case value (:numeric-nan #xc000)
                       (:numeric-positive-infinity #xd000)
                       (:numeric-negative-infinity #xf000))))
    (if special
        (concatenate '(vector (unsigned-byte 8))
                     (u16-to-bytes 0) (u16-to-bytes 0)
                     (u16-to-bytes special) (u16-to-bytes (if (= special #xc000) 0 32)))
        (let* ((packed (sql-numeric-to-packed-octets value))
               (header (page-u16 packed 4))
               (short (= (logand header #xc000) #x8000))
               (offset (if short 6 8))
               (weight (if short
                           (let ((w (logand header #x7f))) (if (logbitp 6 w) (- w 128) w))
                           (let ((w (page-u16 packed 6))) (if (logbitp 15 w) (- w 65536) w))))
               (sign (if (if short (logbitp 13 header) (logbitp 14 header)) #x4000 0))
               (count (/ (- (length packed) offset) 2))
               (result (make-array (+ 8 (* 2 count)) :element-type '(unsigned-byte 8))))
          (replace result (u16-to-bytes count))
          (replace result (u16-to-bytes (logand weight #xffff)) :start1 2)
          (replace result (u16-to-bytes sign) :start1 4)
          (replace result (u16-to-bytes (sql-numeric-scale value)) :start1 6)
          (dotimes (i count)
            (replace result (u16-to-bytes (page-u16 packed (+ offset (* 2 i))))
                     :start1 (+ 8 (* 2 i))))
          result))))

(defvar *extended-binary-array-element-number* nil
  "One-based element index while a binary array delegates to a scalar receiver.")

(defun report-extended-binary-trailing-data (parameter-number)
  (if *extended-binary-array-element-number*
      (ereport "22P03" "improper binary format in array element ~d"
               *extended-binary-array-element-number*)
      (ereport "22P03" "incorrect binary data format in bind parameter ~d" parameter-number)))

(defun extended-binary-numeric-input (bytes parameter-number)
  "Read numeric_recv's base-10000 representation, truncating to display scale."
  (labels ((u16 (offset)
             (when (< (length bytes) (+ offset 2))
               (ereport "08P01" "insufficient data left in message"))
             (+ (ash (aref bytes offset) 8) (aref bytes (1+ offset)))))
    (let* ((count (u16 0)) (encoded-weight (u16 2))
                           (weight (if (logbitp 15 encoded-weight) (- encoded-weight 65536) encoded-weight))
                           (sign (u16 4))
                           (scale (progn
                                    (unless (member sign '(#x0000 #x4000 #xc000 #xd000 #xf000))
                                      (ereport "22P03" "invalid sign in external \"numeric\" value"))
                                    (u16 6))))
      (when (> scale #x3fff) (ereport "22P03" "invalid scale in external \"numeric\" value"))
      (let ((acc 0))
        (dotimes (i count)
          (let ((digit (u16 (+ 8 (* 2 i)))))
            (when (>= digit 10000) (ereport "22P03" "invalid digit in external \"numeric\" value"))
            (setf acc (+ (* acc 10000) digit))))
        (unless (= (length bytes) (+ 8 (* 2 count)))
          (report-extended-binary-trailing-data parameter-number))
        (case sign
          (#xc000 :numeric-nan) (#xd000 :numeric-positive-infinity) (#xf000 :numeric-negative-infinity)
          (otherwise
           (let* ((exponent (+ scale (* 4 (- (1+ weight) count))))
                  (coefficient (if (minusp exponent)
                                   (floor acc (expt 10 (- exponent)))
                                   (* acc (expt 10 exponent)))))
             (when (and (not (zerop coefficient))
                        (> (- (length (write-to-string coefficient :base 10)) scale) 131072))
               (ereport "22003" "value overflows numeric format"))
             (make-sql-decimal (if (= sign #x4000) (- coefficient) coefficient) scale))))))))

(defun extended-binary-temporal-input (bytes type parameter-number)
  "Decode temporal fields in C receiver order, checking range before trailing bytes."
  (let ((offset 0)
        (size (length bytes)))
    (flet ((read-field (integer-type)
             (let ((end (+ offset (sql-integer-byte-width integer-type))))
               (when (> end size)
                 (ereport "08P01" "insufficient data left in message"))
               (prog1 (sql-bytea-to-integer (if (and (zerop offset) (= end size))
                                                bytes
                                                (subseq bytes offset end))
                                            integer-type)
                 (setf offset end)))))
      (let* ((value (read-field (if (eq type :date) :int4 :int8)))
             (result
               (ecase type
                 (:date
                  (unless (or (= value +int4-min+) (= value +int4-max+)
                              (<= (- +postgres-epoch-julian-day+) value
                                  (- 2147483493 +postgres-epoch-julian-day+)))
                    (ereport "22008" "date out of range"))
                  value)
                 ((:time :timetz)
                  (unless (<= 0 value +sql-microseconds-per-day+)
                    (ereport "22008" "time out of range"))
                  (if (eq type :time)
                      value
                      (let ((zone (read-field :int4)))
                        (unless (< -57600 zone 57600)
                          (ereport "22009" "time zone displacement out of range"))
                        (make-sql-timetz value zone))))
                 ((:timestamp :timestamptz)
                  (unless (or (= value +int8-min+) (= value +int8-max+)
                              (and (<= -211813488000000000 value)
                                   (< value 9223371331200000000)))
                    (ereport "22008" "timestamp out of range"))
                  value)
                 (:interval
                  (let* ((days (read-field :int4))
                         (months (read-field :int4)))
                    (make-sql-interval months days value))))))
        (when (< offset size)
          (report-extended-binary-trailing-data parameter-number))
        result))))

(defun extended-binary-bit-input (bytes parameter-number)
  "Decode PostgreSQL's bit count and MSB-first bytes, ignoring padding bits."
  (let ((size (length bytes)))
    (when (< size 4)
      (ereport "08P01" "insufficient data left in message"))
    (let* ((count (bytes-to-u32 bytes 0))
           (expected (+ 4 (ceiling count 8))))
      (when (> count +sql-bit-max-input-length+)
        (ereport "22P03" "invalid length in external bit string"))
      (when (< size expected)
        (ereport "08P01" "insufficient data left in message"))
      (when (> size expected)
        (report-extended-binary-trailing-data parameter-number))
      (unpack-sql-bit-bytes bytes 4 count))))

(defun report-missing-aclitem-binary-input ()
  (ereport "42883" "no binary input function available for type aclitem"))

(defun extended-binary-array-input (bytes element-type parameter-number &key catalog-vector-type)
  "Decode a PostgreSQL array using the scalar codec for each non-NULL element."
  (let ((offset 0)
        (size (length bytes)))
    (flet ((read-word (&optional signed-p)
             (when (> (+ offset 4) size)
               (ereport "08P01" "insufficient data left in message"))
             (let ((word (bytes-to-u32 bytes offset)))
               (incf offset 4)
               (if (and signed-p (logbitp 31 word)) (- word #x100000000) word))))
      (let ((rank (read-word t)))
        (when (minusp rank)
          (ereport "22P03" "invalid number of dimensions: ~d" rank))
        (when (> rank 6)
          (ereport "54000" "number of array dimensions (~d) exceeds the maximum allowed (6)" rank))
        (unless (member (read-word t) '(0 1))
          (ereport "22P03" "invalid array flags"))
        (let ((received-oid (read-word))
              (expected-oid (type-oid element-type)))
          (when (and (< received-oid 10000) (< expected-oid 10000)
                     (/= received-oid expected-oid))
            (ereport "42804" "binary data has array element type ~d (~a) instead of expected ~d (~a)"
                     received-oid (sql-format-type received-oid -1)
                     expected-oid (sql-format-type expected-oid -1))))
        (let ((dimensions nil) (bounds nil) (count (if (zerop rank) 0 1)))
          (dotimes (axis rank)
            (push (read-word t) dimensions)
            (push (read-word t) bounds))
          (setf dimensions (nreverse dimensions)
                bounds (nreverse bounds))
          (dolist (dimension dimensions)
            (setf count (* count dimension))
            (when (or (minusp dimension) (> count +int4-max+))
              (ereport "54000" "array size exceeds the maximum allowed")))
          (when (> count (floor #x3fffffff 8))
            (ereport "54000" "array size exceeds the maximum allowed"))
          (loop for dimension in dimensions for bound in bounds
                when (> (+ dimension bound) +int4-max+)
                  do (ereport "54000" "array lower bound is too large: ~d" bound))
          ;; The array receiver validates its header before resolving the element codec.
          (when (eq element-type :aclitem)
            (report-missing-aclitem-binary-input))
          (let ((elements (make-array (min count 256) :adjustable t :fill-pointer 0)))
            (dotimes (index count)
              (let* ((length (read-word t))
                     (end (+ offset length)))
                (unless (and (>= length -1) (<= end size))
                  (ereport "22P03" "insufficient data left in message"))
                (vector-push-extend
                 (if (= length -1)
                     +null+
                     (let ((*extended-binary-array-element-number* (1+ index)))
                       (prog1 (extended-binary-input (subseq bytes offset end) element-type parameter-number)
                         (setf offset end))))
                 elements)))
            (when (and catalog-vector-type
                       (or (/= rank 1) (zerop count) (not (eql (first bounds) 0))
                           (find +null+ elements :test #'eq)))
              (ereport "22P03" "invalid ~a data" (string-downcase catalog-vector-type)))
            (when (< offset size)
              (report-extended-binary-trailing-data parameter-number))
            (let ((values (coerce elements 'simple-vector)))
              (if (eq catalog-vector-type :oidvector)
                  (make-sql-oidvector values)
                  (make-sql-array :element-type-id element-type :elements values
                                  :dimensions (unless (zerop count) dimensions)
                                  :lower-bounds (unless (zerop count) bounds))))))))))

(defun extended-binary-inet-input (bytes parameter-number)
  "Read PostgreSQL network_recv's family, mask and address in wire order."
  (flet ((octet (index)
           (when (>= index (length bytes))
             (ereport "08P01" "no data left in message"))
           (aref bytes index)))
    (let* ((size (case (octet 0)
                   (2 4)
                   (3 16)
                   (otherwise (ereport "22P03" "invalid address family in external \"inet\" value"))))
           (prefix (octet 1)))
      (when (> prefix (* size 8))
        (ereport "22P03" "invalid bits in external \"inet\" value"))
      (octet 2) ; The INET receiver ignores the CIDR flag.
      (unless (= (octet 3) size)
        (ereport "22P03" "invalid length in external \"inet\" value"))
      (let ((end (+ 4 size)))
        (octet (1- end))
        (when (> (length bytes) end)
          (report-extended-binary-trailing-data parameter-number))
        (make-sql-inet :address (subseq bytes 4 end) :prefix prefix)))))

(defun invalid-extended-utf8-input (bytes start end)
  "Report the first invalid UTF-8 sequence using PostgreSQL's byte spelling.
The decoder can report a position inside a multibyte character. The
logical-stream validator consumes bytes and permits NUL, so it cannot identify
the invalid span in a Bind field."
  (loop with offset = start
        with interrupt-at = (+ start 4096)
        while (< offset end)
        do (when (>= offset interrupt-at)
             (check-for-interrupts)
             (setf interrupt-at (+ offset 4096)))
           (let* ((lead (aref bytes offset))
                  (width (cond ((<= #xc0 lead #xdf) 2)
                               ((<= #xe0 lead #xef) 3)
                               ((<= #xf0 lead #xf7) 4)
                               (t 1)))
                  (next (+ offset width)))
             (unless (or (<= 1 lead #x7f)
                         (and (> width 1) (<= next end) (<= #xc2 lead #xf4)
                              (let ((second (aref bytes (1+ offset))))
                                (<= (case lead (#xe0 #xa0) (#xf0 #x90) (otherwise #x80))
                                    second
                                    (case lead (#xed #x9f) (#xf4 #x8f) (otherwise #xbf))))
                              (loop for index from (+ offset 2) below next
                                    always (<= #x80 (aref bytes index) #xbf))))
               (ereport "22021" "invalid byte sequence for encoding \"UTF8\": ~{0x~(~2,'0x~)~^ ~}"
                        (loop for index from offset below (min next end)
                              collect (aref bytes index))))
             (setf offset next)))
  (ereport "22021" "invalid UTF-8 in parameter"))

(defun decode-extended-parameter-text (bytes start end)
  "Decode the UTF-8 Bind field from START inclusive to END exclusive.
Reject malformed sequences and embedded NULs. Return an independent string
with compact storage for ASCII input."
  (let ((text (handler-case (bytes->string bytes :start start :end end :compact-ascii-p t)
                (sb-int:character-decoding-error ()
                  (invalid-extended-utf8-input bytes start end)))))
    (when (position (code-char 0) text)
      (invalid-extended-utf8-input bytes start end))
    text))

(defun extended-binary-input (bytes type parameter-number)
  (let ((element (sql-array-element-type type)))
    (when element
      (unless (extended-binary-type-p type)
        (ereport "0A000" "unsupported binary array element type"))
      (return-from extended-binary-input
        (extended-binary-array-input bytes element parameter-number))))
  (case type
    ((:int2 :int4 :int8 :float4 :float8 :pg-lsn :oid8 :xid8)
     (let* ((integer-type (case type (:float4 :int4) ((:float8 :pg-lsn :oid8 :xid8) :int8) (otherwise type)))
            (width (sql-integer-byte-width integer-type)))
       (check-extended-binary-exact-length bytes width parameter-number)
       (let ((value (sql-bytea-to-integer bytes integer-type)))
         (case type
           ((:float4 :float8) (sql-float-from-bits (ldb (byte (* 8 width) 0) value) type))
           ((:pg-lsn :oid8 :xid8) (ldb (byte 64 0) value))
           (otherwise value)))))
    ((:oid :xid :regclass :regtype :regnamespace :regcollation :regproc :regprocedure :regoperator)
     (check-extended-binary-exact-length bytes 4 parameter-number)
     (bytes-to-u32 bytes 0))
    ((:bool :char)
     (check-extended-binary-exact-length bytes 1 parameter-number "no data left in message")
     (if (eq type :char) (aref bytes 0) (not (zerop (aref bytes 0)))))
    (:void
     (unless (zerop (length bytes))
       (ereport "22P03" "incorrect binary data format in bind parameter ~d" parameter-number))
     0)
    (:uuid
     (check-extended-binary-exact-length bytes +sql-uuid-size+ parameter-number)
     (sql-uuid-from-octets bytes))
    ((:date :time :timetz :timestamp :timestamptz :interval)
     (extended-binary-temporal-input bytes type parameter-number))
    (:int2vector (extended-binary-array-input bytes :int2 parameter-number :catalog-vector-type :int2vector))
    (:oidvector (extended-binary-array-input bytes :oid parameter-number :catalog-vector-type :oidvector))
    ((:bit :varbit) (extended-binary-bit-input bytes parameter-number))
    (:inet (extended-binary-inet-input bytes parameter-number))
    (:record (ereport "0A000" "input of anonymous composite types is not implemented"))
    (:bytea bytes)
    (:numeric (extended-binary-numeric-input bytes parameter-number))
    (otherwise
     (let* ((start (if (eq type :jsonb)
                       (progn
                         (when (zerop (length bytes)) (ereport "08P01" "insufficient data left in message"))
                         (unless (= (aref bytes 0) 1)
                           (ereport "XX000" "unsupported jsonb version number ~d" (aref bytes 0)))
                         1)
                       0))
            (text (decode-extended-parameter-text bytes start (length bytes))))
       (when (and (eq type :name) (>= (length bytes) 64))
         (ereport "42622" "identifier too long"))
       (sql-cast-value text :text type -1)))))

(defun extended-select-result-formats (formats columns)
  (let ((count (length columns)) (nformats (length formats)))
    (unless (or (<= nformats 1) (= nformats count))
      (ereport "08P01" "invalid result format count"))
    (let ((result (make-array count)))
      (loop for column in columns for index from 0
            for remaining = formats then (rest remaining)
            for format = (case nformats (0 0) (1 (first formats)) (otherwise (first remaining)))
            do (unless (or (= format 0) (and (= format 1)
                                             (let* ((oid (result-column-type-oid column))
                                                    (type (or (sql-type-from-oid oid)
                                                              (when (sql-composite-row-type-by-oid oid) :record)
                                                              (extended-type-from-oid oid))))
                                               ;; C resolves the scalar ACL sender when the first row is emitted.
                                               (or (eq type :aclitem) (extended-binary-output-type-p type)))))
                 (ereport "0A000" "unsupported binary result format"))
               (setf (aref result index) format
                     (result-column-format column) format))
      result)))

(defun extended-initial-parameter-types (ast oids)
  "Allocate parameter slots, leaving absent, zero and UNKNOWNOID slots inferable."
  (let ((count (length oids)))
    (labels ((visit (node)
               (cond
                 ((sql-derived-relation-p node)
                  (visit (sql-derived-relation-query node)))
                 ((consp node)
                  (if (eq (first node) :parameter)
                      (let ((index (second node)))
                        (unless (<= 1 index #xffff)
                          (ereport "42P02" "there is no parameter $~a" index))
                        (setf count (max count index)))
                      (loop for tail = node then (cdr tail)
                            while (consp tail) do (visit (car tail))))))))
      ;; Inline routine bodies use the routine's declared arguments, not
      ;; the parameters of the protocol statement that defines the routine.
      (unless (eq (getf ast :type) :create-function)
        (visit ast)))
    (let ((types (make-array count :initial-element nil)))
      (loop for oid in oids for slot from 0
            unless (member oid '(0 705))
              do (setf (svref types slot) (extended-type-from-oid oid)))
      types)))

(defun extended-empty-parameter-type (oid)
  "Resolve a declared OID at Bind for a SQL string without a statement."
  (if (= oid 705)
      :text
      (or (sql-type-from-oid oid)
          (ereport "XX000" "cache lookup failed for type ~d" oid))))

(defun extended-session-setting-statement-p (ast)
  "Identify utility statements whose analysis needs no relation snapshot."
  (member (getf ast :type) '(:set :reset :show)))

(defun extended-catalog-ddl-p (ast)
  "Recognize catalog utilities resolved by the executor at Execute."
  (or (role-change-statement-p ast)
      (member (getf ast :type)
              '(:create-function :alter-function :drop-function :comment-function :language-acl :create-table :drop-table :alter-table
                :create-view :drop-view :create-index :drop-index))))

(defun extended-apply-parse (stream state operation)
  (destructuring-bind (kind name sql oids &aux (activity-text (publish-backend-activity-query *backend* sql)))
      operation
    (declare (ignore kind))
    (when (zerop (length name))
      (remhash "" (extended-query-state-statements state)))
    (when (and (plusp (length name)) (gethash name (extended-query-state-statements state)))
      (ereport "42P05" "prepared statement already exists"))
    (let* ((statements (parse-statements sql :collect-statement-text-p *statement-statistics-store*))
           (ast (first statements))
           (concurrent (concurrent-index-ddl-p ast))
           ;; With no expression to analyze, keep the declared OIDs verbatim.
           (types (if ast (extended-initial-parameter-types ast oids) (coerce oids 'vector))))
      (check-rewind-sql-statements statements)
      (when (rest statements)
        (ereport "42601" "cannot insert multiple commands into a prepared statement"))
      (unless (or (null ast) concurrent (extended-catalog-ddl-p ast)
                  (member (getf ast :type)
                          '(:insert :update :delete :merge :select :do :call :copy-from :declare-cursor
                            :fetch-cursor :move-cursor :deallocate :show :reset :explain))
                  (and (eq (getf ast :type) :set)
                       (not (getf ast :transaction-options-p))
                       (not (getf ast :session-characteristics-p))))
        (ereport "0A000" "unsupported statement in extended query"))
      (when (and (not concurrent) (eq (backend-state *backend*) :idle))
        (sb-sys:without-interrupts
          (begin-query-transaction)
          (setf (extended-query-state-implicit-p state) t)))
      (when (and ast (eq (backend-state *backend*) :aborted))
        (ereport "25P02" "current transaction is aborted, commands ignored until end of transaction block"))
      ;; Parse establishes the repeatable-read horizon; planned relation
      ;; readers remain registered until transaction end.
      (let* ((*query-parameter-types* types)
             (*fold-window-frame-offsets-p* nil)
             (*unresolved-query-parameter-occurrences* nil)
             (*prepared-routine-bindings*
               (make-prepared-routine-bindings :search-path (effective-sql-search-path)))
             (*prepared-coercions* nil)
             (*record-prepared-coercions-p* t)
             (signature
               (cond ((or (null ast) concurrent (extended-catalog-ddl-p ast)
                          (eq (getf ast :type) :do))
                      nil)
                     ((extended-session-setting-statement-p ast)
                      (extended-result-signature (extended-statement-result-columns ast)))
                     (t
                      (with-statement-snapshot
                          (snapshot (lambda (registration) (statement-start registration nil)))
                        (extended-result-signature (extended-statement-result-columns ast t))))))
             (statement (make-extended-statement :ast ast :types types :result-signature signature
                                                 :coercions *prepared-coercions*
                                                 :routine-bindings *prepared-routine-bindings*
                                                 :activity-text activity-text)))
        (validate-query-parameter-occurrences)
        (let ((unknown (position nil types)))
          (when unknown
            (report-unresolved-query-parameter (1+ unknown))))
        (setf (gethash name (extended-query-state-statements state)) statement))
      (unless (eq (backend-state *backend*) :idle)
        (incf (backend-command-id *backend*)))
      (write-message stream #\1 #()))))

(defun publish-extended-prepared-analysis (statement)
  "Keep the validated dependency bindings and their coercions together."
  (sb-sys:without-interrupts
    (setf (extended-statement-routine-bindings statement) *prepared-routine-bindings*
          (extended-statement-coercions statement) *prepared-coercions*)))

(defun decode-extended-bind-parameters (types formats ranges payload &optional raw-oids-p)
  "Decode fields in wire order and verify the spool before portal initialization."
  (let* ((uniform-format (case (length formats) (0 0) (1 (first formats))))
         (format-vector (unless uniform-format (coerce formats 'vector)))
         (values (make-array (length ranges))))
    (loop for range in ranges for index from 0
          for type-id = (aref types index)
          for type = (if raw-oids-p (extended-empty-parameter-type type-id) type-id)
          for format = (or uniform-format (aref format-vector index))
          do (when (and range (eq type :pg-node-tree))
               (ereport "0A000" "cannot accept a value of type pg_node_tree"))
             (when (and (= format 1) (eq type :aclitem))
               (report-missing-aclitem-binary-input))
             (when (and (= format 1)
                        (not (or (extended-binary-type-p type)
                                 (and (null range) (eq type :pg-node-tree)))))
               (ereport "0A000" "unsupported binary parameter format"))
             (setf (aref values index)
                   (if (null range) +null+
                       (let* ((spooled (extended-bind-spool-p payload))
                              (bytes (if spooled (extended-bind-spool-field payload range) payload))
                              (start (if spooled 0 (car range)))
                              (end (+ start (cdr range))))
                         (if (= format 0)
                             (or (and (member type '(:int2 :int4 :int8))
                                      (sql-plain-decimal-integer bytes start end type))
                                 (let ((text (decode-extended-parameter-text bytes start end)))
                                   (if (eq type :void) 0 (sql-cast-value text :text type -1))))
                             (extended-binary-input (if spooled bytes (subseq bytes start end)) type (1+ index)))))))
    (when (extended-bind-spool-p payload) (extended-verify-bind-spool payload))
    values))

(defun extended-apply-bind (stream state operation payload)
  (destructuring-bind (kind portal name formats ranges results) operation
    (declare (ignore kind))
    (let* ((statement (gethash name (extended-query-state-statements state)))
           (*prepared-coercions* (when statement (extended-statement-coercions statement)))
           (*record-prepared-coercions-p* nil)
           (concurrent (and statement (concurrent-index-ddl-p (extended-statement-ast statement)))))
      (unless statement (ereport "26000" "prepared statement does not exist"))
      (publish-backend-activity-query *backend* (extended-statement-activity-text statement) :immutable-p t)
      (when (eq (backend-state *backend*) :aborted)
        (ereport "25P02" "current transaction is aborted, commands ignored until end of transaction block"))
      (when (and (not concurrent) (eq (backend-state *backend*) :idle))
        (sb-sys:without-interrupts
          (begin-query-transaction)
          (setf (extended-query-state-implicit-p state) t)))
      (when (and (plusp (length portal)) (gethash portal (extended-query-state-portals state)))
        (ereport "42P03" "portal already exists"))
      (when (zerop (length portal)) (extended-drop-portal state ""))
      (unless (= (length ranges) (length (extended-statement-types statement)))
        (ereport "08P01" "bind parameter count mismatch"))
      (unless (and (or (null (rest formats)) (= (length formats) (length ranges)))
                   (every (lambda (format) (member format '(0 1))) formats))
        (ereport "08P01" "invalid parameter formats"))
      ;; Bind admits relation readers before taking a SELECT snapshot.
      ;; Admit the RR horizon first so those readers cannot block TRUNCATE
      ;; while waiting for its schema writer lease. DML in RC still snapshots
      ;; at Execute.
      (when (and (not concurrent)
                 (extended-statement-ast statement)
                 (eq (backend-isolation-level *backend*) :repeatable-read)
                 (not (eq (getf (extended-statement-ast statement) :type) :do))
                 (not (extended-catalog-ddl-p (extended-statement-ast statement)))
                 (not (extended-session-setting-statement-p (extended-statement-ast statement))))
        (unless (recovery-in-progress-p)
          (prepare-xid-wraparound-for-statement *backend*))
        (ensure-transaction-snapshot *backend* (backend-command-id *backend*))
        (setf (backend-first-snapshot-set *backend*) t))
      (let* ((*prepared-routine-bindings* (extended-statement-routine-bindings statement))
             (returns-rows-p (extended-statement-returns-rows-p statement))
             (type (getf (extended-statement-ast statement) :type))
             (select-p (eq type :select))
             (dml-p (member type '(:insert :update :delete :merge)))
             (utility-rows-p (and returns-rows-p (not (or select-p dml-p))))
             (*query-parameter-types* (extended-statement-types statement))
             (bound-call (when (eq type :call)
                           (prepare-call-statement (extended-statement-ast statement))))
             (columns (when (or utility-rows-p (eq type :call))
                        (extended-check-result-signature
                         statement (extended-statement-result-columns (extended-statement-ast statement)
                                                                      t bound-call))))
             (result-formats (when utility-rows-p (extended-select-result-formats results columns)))
             (types (extended-statement-types statement))
             (values (decode-extended-bind-parameters
                      types formats ranges payload (null type))))
        (let ((bound (make-extended-portal :statement statement :values values :bound-call bound-call
                                           :returns-rows-p returns-rows-p
                                           :result-columns columns :result-formats result-formats)))
          (cond (select-p
                 (let ((*admitting-prepared-bootstrap-plans-p* t))
                   (extended-initialize-select-portal bound :result-format-codes results)))
                (dml-p
                 (extended-initialize-dml-portal bound results)))
          (sb-sys:without-interrupts
            (when select-p
              (setf (prepared-routine-bindings-bootstrap-planned-p *prepared-routine-bindings*) t))
            (publish-extended-prepared-analysis statement)
            (setf (gethash portal (extended-query-state-portals state)) bound))
          (let ((*buffered-select-stream* (and select-p stream)))
            (write-message stream #\2 #())))))))

(defun extended-execute-concurrent-index (stream state ast)
  "Finish a standalone utility immediately, preserving the surrounding Sync."
  (when (and (extended-query-state-implicit-p state)
             (not (extended-query-state-executed-in-cycle-p state))
             (not (backend-explicit *backend*)))
    ;; Parse and Bind can establish a planning horizon. With no prior Execute
    ;; this is not an implicit pipeline transaction for utility admission.
    (commit-transaction)
    (setf (extended-query-state-implicit-p state) nil))
  (let ((*deferred-command-completes* nil))
    (let ((*defer-command-complete-p* t))
      (execute-concurrent-index stream ast))
    (extended-clear-portals-for-backend *backend*)
    (dolist (response (nreverse *deferred-command-completes*))
      (apply #'send-command-complete response)))
  (clear-statement-timeout)
  t)

(defun publish-extended-portal-activity (portal)
  (let* ((statement (extended-portal-statement portal))
         (queryid
           (cond
             ((extended-portal-select-p portal)
              (let ((execution (extended-select-execution-for portal)))
                (when execution (extended-select-execution-queryid execution))))
             ((member (getf (extended-statement-ast statement) :type) '(:insert :update :delete :merge))
              (let ((execution (extended-dml-execution-for portal)))
                (when execution (extended-dml-execution-queryid execution)))))))
    (publish-backend-activity-query *backend* (extended-statement-activity-text statement)
                                    :queryid queryid :immutable-p t)))

(defun packed-fetch-source-p (cursor)
  "Check that the remaining output cannot execute SQL while charging the FETCH spill."
  (or (extended-portal-scroll-spool cursor)
      ;; Scroll and hold spools fill the requested range before emitting it.
      (let* ((execution (extended-select-execution-for cursor))
             (owner (and execution (extended-select-execution-owner execution)))
             (plan (and execution (query-plan-physical (extended-select-execution-plan execution))))
             (relations (and owner (query-execution-owner-binding owner '*subquery-registered-relations*)))
             (scan (third plan)))
        (labels ((simple-comparison-p (qual)
                   (or (null qual)
                       (every
                        (lambda (item)
                          (multiple-value-bind (column operator value type parameter) (index-comparison-constant item)
                            (declare (ignore operator value))
                            (and column (member type '(:int2 :int4 :int8))
                                 (or (null parameter) (eq (first parameter) :parameter)))))
                        (where-conjuncts qual)))))
          (and (terminal-wire-column-slot plan)
               (loop while (eq (first scan) :filter)
                     always (simple-comparison-p (second scan))
                     do (setf scan (third scan)))
               (member (first scan) '(:seq-scan :index-scan))
               (let ((relation (physical-scan-relation scan relations)))
                 (and (not (getf relation :row-source))
                      (not (getf relation :join-order-base))
                      (or (eq (first scan) :seq-scan)
                          (and (simple-comparison-p (fifth scan))
                               (let ((parameter (physical-index-scan-parameter scan)))
                                 (or (null parameter)
                                     (eq (first parameter) :parameter))))))))))))

(defconstant +packed-fetch-run-byte-capacity+ (- +query-sort-spill-buffer-size+ 9)
  "Available wire bytes after the compact envelope, vector header, octet header and marker.")

(defun packable-binary-fetch-row-p (row field-type)
  "Recognize rows whose bounded binary encoder cannot need a renderer."
  (and (typep row 'simple-vector) (= (length row) 1)
       (let ((value (aref row 0)))
         (or (eq value +null+)
             (case field-type
               (:int2 (typep value '(signed-byte 16)))
               (:int4 (typep value '(signed-byte 32)))
               (:int8 (typep value '(signed-byte 64)))
               ((:text :varchar :bytea)
                (and (typep value '(simple-array (unsigned-byte 8) (*)))
                     (<= (length value)
                         (- +packed-fetch-run-byte-capacity+ +single-field-data-row-overhead+)))))))))

(defun spool-extended-fetch-rows (portal ast cursor spool targets pack-p)
  "Materialize FETCH under the cursor owner and return the SQL row count for a packed spill."
  (let ((frames nil) (packet nil) (view nil) (emitted-packet-p nil)
                     (formats (extended-portal-result-formats portal))
                     (field-type (getf (first targets) :type))
                     (rows 0) (used 0)
                     (*extended-fetch-portal* portal)
                     (temp-owner *query-temp-cleanup-owner*))
    (labels ((append-row (row)
               ;; Spill I/O belongs to FETCH, even while the cursor produces rows.
               (query-row-spool-append spool row #'query-row-spool-spill temp-owner))
             (flush-frames ()
               (when (plusp used)
                 ;; The spill stream is already open and copies the displaced input
                 ;; synchronously. Never pass this scratch to the in-memory spool.
                 (setf (fill-pointer view) used)
                 (append-row packet)
                 (setf emitted-packet-p t used 0)))
             (pack-row (row)
               (let ((*select-result-formats* formats))
                 (if (packable-binary-fetch-row-p row field-type)
                     (let ((end (encode-small-select-data-row row targets frames used)))
                       (unless end
                         (flush-frames)
                         (setf end (encode-small-select-data-row row targets frames)))
                       (if end
                           (setf used end)
                           (append-row row)))
                     (progn (flush-frames) (append-row row)))))
             (pack-prefix (retained)
               (setf frames (make-array +packed-fetch-run-byte-capacity+
                                        :element-type '(unsigned-byte 8))
                     view (make-array (length frames)
                                      :element-type '(unsigned-byte 8)
                                      :displaced-to frames :fill-pointer 0)
                     packet (vector view t)
                     (query-row-spool-count spool) 0)
               (when retained
                 ;; Keep the first DataRow on the sender's immediate flush path.
                 (append-row (first retained))
                 (dolist (row (rest retained)) (pack-row row))
                 ;; The normal append writes the threshold-crossing row next.
                 (flush-frames)))
             (begin-spill (spool)
               ;; A finite quota must see the ordinary spill byte accounting.
               (query-row-spool-spill
                spool (when (and (not (effective-query-temp-file-limit *backend*))
                                 (packed-fetch-source-p cursor))
                        #'pack-prefix)))
             (receive (row)
               (if frames
                   (pack-row row)
                   (query-row-spool-append spool row #'begin-spill temp-owner))
               (incf rows)))
      (exec-fetch-cursor nil ast
                         (if pack-p #'receive #'append-row)
                         (when pack-p #'flush-frames))
      (when emitted-packet-p rows))))

(defun in-memory-scalar-fetch-count (ast targets)
  "Return the capacity when a flat scalar result fits within work_mem."
  (let ((count (getf ast :count))
        (target (first targets)))
    (when (and target (null (rest targets))
               (eq (getf ast :direction) :forward) (typep count '(integer 1 *)))
      (let ((value-bytes
              (case (getf target :type)
                ((:int2 :int4 :int8 :bool :oid :xid) 24)
                (:varchar
                 (let ((length (sql-varchar-typmod-length (or (getf target :typmod) -1))))
                   (when length (+ +query-spill-vector-overhead+ (* 4 length))))))))
        (when (and value-bytes
                   (<= count (floor (- (effective-query-work-memory-bytes)
                                       ;; Two value vectors can coexist with the scratch row.
                                       (* 3 +query-spill-vector-overhead+) 8)
                                    (+ 16 (max value-bytes (query-spill-value-size +null+))))))
          count)))))

(defun materialize-scalar-fetch-iterator (portal ast capacity)
  "Retain scalar values before replaying them through one borrowed row."
  (let ((values (make-array (min capacity 512)))
        (count 0)
        (*extended-fetch-portal* portal))
    (flet ((receive (row)
             ;; A large request can return few rows. Grow only as they arrive.
             (when (= count (length values))
               (setf values (replace (make-array (min capacity (* 2 count))) values)))
             (setf (svref values count) (svref row 0))
             (incf count)))
      (let ((*scalar-fetch-receiver* #'receive))
        (exec-fetch-cursor nil ast *scalar-fetch-receiver*)))
    (let ((row (make-array 1))
          (position 0))
      (make-sql-iterator
       (lambda ()
         (when (< position count)
           (setf (svref row 0) (svref values position))
           (incf position)
           (values row t)))
       (lambda ()
         (setf values nil (svref row 0) nil))))))

(defconstant +fetch-wire-buffer-capacity+ (* 512 1024)
  "Maximum cached wire buffer size for one backend.")

(defvar *fetch-wire-buffer-leased-p* nil)

(defun canonical-fetch-wire-column-p (plan owner)
  "Check that the index iterator can pass the projected inline span to FETCH."
  (let* ((demand (query-execution-owner-binding owner '*select-wire-text-demand*))
         (scan (car demand))
         (slot (terminal-wire-column-slot plan)))
    (when (and (eq (first scan) :index-scan) (member slot (cdr demand)))
      (let* ((relations (query-execution-owner-binding owner '*subquery-registered-relations*))
             (table (getf (physical-scan-relation scan relations) :table))
             (columns (pg-class-columns table)))
        (and (= slot (1- (length columns)))
             (notany #'pg-column-dropped-p columns)
             (loop for index below slot
                   always (fixed-heap-column-reader (aref columns index))))))))

(defun extended-fetch-wire-buffer (portal cursor targets capacity)
  "Lease candidates are binary, direct, nonscrolling varchar FETCH commands."
  (when (and *backend* capacity
             (equalp (extended-portal-result-formats portal) #(1))
             (not (or (extended-portal-scroll-p cursor)
                      (extended-portal-hold-p cursor)
                      (extended-portal-scroll-spool cursor)))
             (eq (getf (first targets) :type) :varchar)
             (packed-fetch-source-p cursor))
    (let* ((execution (extended-select-execution-for cursor))
           (owner (extended-select-execution-owner execution))
           (plan (query-plan-physical (extended-select-execution-plan execution)))
           (width (sql-varchar-typmod-length (getf (first targets) :typmod)))
           (payload (* 4 width))
           (size (* capacity (+ +single-field-data-row-overhead+ payload)))
           (buffer (backend-fetch-wire-buffer *backend*))
           (existing-size (if buffer (length buffer) 0))
           (growth-size (if (< existing-size size) size 0)))
      (when (and (canonical-fetch-wire-column-p plan owner)
                 (<= size +fetch-wire-buffer-capacity+)
                 ;; Allow both the leased bytes and the scalar fallback budget.
                 (<= (+ existing-size growth-size
                        (* capacity (+ 16 +query-spill-vector-overhead+ payload)))
                     (effective-query-work-memory-bytes)))
        (values (if (and buffer (>= (length buffer) size))
                    buffer
                    (setf (backend-fetch-wire-buffer *backend*)
                          (make-array size :element-type '(unsigned-byte 8))))
                payload)))))

(defun materialize-wire-fetch-iterator (portal ast buffer max-payload)
  "Stage complete frames under the scan lease and expose them after FETCH succeeds."
  (let ((rows nil) (count 0) (used 0) (run-start 0) (pending nil)
                   (*extended-fetch-portal* portal))
    (labels ((finish-run ()
               (unless (= run-start used)
                 (push (vector (make-array (- used run-start)
                                           :element-type '(unsigned-byte 8)
                                           :displaced-to buffer :displaced-index-offset run-start)
                               t)
                       rows)
                 (setf run-start used)))
             (stage (source begin end)
               (when (and (plusp count) (<= (- end begin) max-payload))
                 (setf pending (encode-select-data-row-span source begin end buffer used))
                 (when pending :staged-fetch-wire-field)))
             (receive (row)
               (let ((value (svref row 0)))
                 (if (eq value :staged-fetch-wire-field)
                     ;; A rejected scan row can overwrite the uncommitted frame.
                     (setf used pending)
                     (progn (finish-run) (push value rows))))
               (incf count)))
      (let ((*scalar-fetch-receiver* #'receive)
            (*canonical-fetch-span-writer* #'stage))
        (exec-fetch-cursor nil ast *scalar-fetch-receiver*))
      (finish-run))
    (setf rows (nreverse rows))
    (let ((row (make-array 1)))
      (values (make-sql-iterator
               (lambda ()
                 (when rows
                   (let ((entry (pop rows)))
                     ;; Packet vectors are distinct from varchar's typed octets.
                     (values (if (simple-vector-p entry)
                                 entry
                                 (progn (setf (svref row 0) entry) row))
                             t))))
               (lambda () (setf rows nil (svref row 0) nil)))
              (when (plusp used) count)))))

(defun materialize-extended-fetch (portal ast &optional pack-p wire-lease)
  "Advance the SQL cursor once and retain this FETCH's rows in the wire portal."
  (let ((owner (make-extended-portal-execution-owner portal :suppress-datum-origins t))
        (spool nil) (store nil))
    (setf (extended-portal-fetch-owner portal) owner)
    (call-with-query-execution-owner
     owner
     (lambda ()
       (let* ((cursor (find-sql-cursor (getf ast :name)))
              (targets (or (extended-portal-hold-targets cursor)
                           (extended-select-execution-targets (extended-select-execution-for cursor))))
              (capacity (in-memory-scalar-fetch-count ast targets)))
         (when capacity
           (multiple-value-bind (buffer max-payload)
               (when wire-lease (extended-fetch-wire-buffer portal cursor targets capacity))
             (multiple-value-bind (iterator packed-count)
                 (if buffer
                     (materialize-wire-fetch-iterator portal ast buffer max-payload)
                     (materialize-scalar-fetch-iterator portal ast capacity))
               (sb-sys:without-interrupts
                 (when buffer (setf (car wire-lease) iterator))
                 (query-execution-owner-add-cleanup owner (lambda () (close-sql-iterator iterator)))
                 (setf (extended-portal-fetch-iterator portal) iterator
                       (extended-portal-fetch-targets portal) targets
                       (extended-portal-fetch-ready-p portal) t))
               (return-from materialize-extended-fetch packed-count))))
         (query-execution-owner-add-cleanup
          owner (lambda () (if store (close-query-replay-store store)
                               (when spool (close-query-row-spool spool)))))
         (setf spool (make-compact-query-row-spool))
         (let ((packed-rows
                 (spool-extended-fetch-rows
                  portal ast cursor spool targets
                  (and pack-p (null (rest targets))
                       (member (getf (first targets) :type) '(:int2 :int4 :int8 :text :varchar :bytea))
                       (equalp (extended-portal-result-formats portal) #(1))))))
           (query-row-spool-seal spool)
           (let ((wire-text-slots
                   (cond (packed-rows
                          ;; The second slot marks packet records. Keep ordinary
                          ;; one-column text fields borrowable in the same spool.
                          (if (member (getf (first targets) :type) '(:text :varchar))
                              '(#*10 #*1)
                              #*10))
                         ((and (query-row-spool-pathname spool)
                               (some (lambda (target) (member (getf target :type) '(:text :varchar)))
                                     targets))
                          (map 'simple-bit-vector
                               (lambda (target) (if (member (getf target :type) '(:text :varchar)) 1 0))
                               targets)))))
             (sb-sys:without-interrupts
               (setf store (adopt-sealed-query-row-spool spool)
                     (extended-portal-fetch-iterator portal)
                     (make-query-replay-reader store :borrow-memory-p t :wire-text-slots wire-text-slots)
                     (extended-portal-fetch-targets portal) targets
                     (extended-portal-fetch-ready-p portal) t)))
           packed-rows))))))

(defun execute-extended-fetch (stream portal ast limit)
  "Read bounded protocol slices from the materialized SQL FETCH."
  (handler-case
      (progn
        (when (extended-portal-fetch-failed-p portal)
          (ereport "55000" "portal cannot be run"))
        (let* ((pack-p (and stream (zerop limit)))
               (wire-lease (when (and pack-p (not *fetch-wire-buffer-leased-p*)) (list nil)))
               (*fetch-wire-buffer-leased-p* t))
          (unwind-protect
               (let* ((packed-rows
                        (unless (extended-portal-fetch-ready-p portal)
                          (materialize-extended-fetch portal ast pack-p wire-lease)))
                      (owner (extended-portal-fetch-owner portal)))
                 (multiple-value-bind (count at-end)
                     (if owner
                         (call-with-query-execution-owner
                          owner
                          (lambda ()
                            (let ((iterator (extended-portal-fetch-iterator portal))
                                  (targets (extended-portal-fetch-targets portal)))
                              (if pack-p
                                  (extended-send-batched-rows stream iterator targets :packed-rows packed-rows)
                                  (extended-send-portal-rows stream iterator targets limit :values-only-p t)))))
                         (values 0 t))
                   (if at-end
                       (progn
                         (unless (extended-close-portal portal)
                           (ereport "58030" "portal cleanup remains incomplete"))
                         (send-command-complete stream "FETCH" count)
                         t)
                       (suspend-extended-portal stream))))
            ;; On a socket or cancellation error, discard arena views before release.
            (when (car wire-lease) (close-sql-iterator (car wire-lease))))))
    (error (condition)
      (setf (extended-portal-fetch-failed-p portal) t)
      (error condition))))

(defun execute-extended-show (stream portal limit)
  "Capture SHOW values on first Execute and drain the result across bounded pulls."
  (unless (extended-portal-executed-p portal)
    (let ((ast (extended-statement-ast (extended-portal-statement portal))))
      (setf (extended-portal-show-rows portal) (show-result-rows (getf ast :name)))))
  ;; Both wire formats encode text as its UTF-8 bytes.
  (loop for count from 1
        while (extended-portal-show-rows portal)
        do (send-data-row-text stream (pop (extended-portal-show-rows portal)))
        when (= count limit)
          do (return-from execute-extended-show (suspend-extended-portal stream)))
  (send-command-complete stream "SHOW")
  t)

(defmacro with-prepared-statement-bindings
    ((statement &key (values nil values-p) (routine-bindings-form nil routine-bindings-p) publish-p)
     &body body)
  "Bind prepared-statement analysis/execution dynamic variables around BODY.
When VALUES is supplied, bind *QUERY-PARAMETER-VALUES* to it.
When ROUTINE-BINDINGS-FORM is supplied, use it instead of the statement's bindings.
PUBLISH-P is a compile-time boolean flag controlling PUBLISH-EXTENDED-PREPARED-ANALYSIS."
  (let ((stmt (gensym "STATEMENT")))
    `(let* ((,stmt ,statement)
            (*query-parameter-types* (extended-statement-types ,stmt))
            ,@(when values-p
                `((*query-parameter-values* ,values)))
            (*prepared-coercions* (extended-statement-coercions ,stmt))
            (*record-prepared-coercions-p* nil)
            (*prepared-routine-bindings*
              ,(if routine-bindings-p
                   routine-bindings-form
                   `(extended-statement-routine-bindings ,stmt))))
       ,(if publish-p
            `(multiple-value-prog1 (progn ,@body)
               (publish-extended-prepared-analysis ,stmt))
            `(progn ,@body)))))

(defun render-extended-explain (portal ast)
  "Render with the bound parameters and the first Execute's statement snapshot."
  (with-prepared-statement-bindings ((extended-portal-statement portal)
                                     :values (extended-portal-values portal)
                                     :publish-p t)
    (with-statement-snapshot
        (snapshot (lambda (registration) (statement-start registration nil)))
      (render-explain ast))))

(defun execute-extended-explain (stream portal limit)
  "Render once, then send bounded TEXT lines or a single JSON row."
  (when (extended-portal-explain-failed-p portal)
    (ereport "55000" "portal cannot be run"))
  (let* ((statement (extended-portal-statement portal))
         (ast (extended-statement-ast statement)))
    (unless (extended-portal-executed-p portal)
      (setf (extended-portal-explain-output portal) (render-extended-explain portal ast)))
    (let ((output (extended-portal-explain-output portal)))
      (when output
        (multiple-value-bind (next complete-p)
            (send-explain-output stream ast output (extended-portal-explain-offset portal) limit)
          (setf (extended-portal-explain-offset portal) next)
          (unless complete-p
            (return-from execute-extended-explain (suspend-extended-portal stream))))))
    (setf (extended-portal-explain-output portal) nil)
    (send-command-complete stream "EXPLAIN")
    t))

(defun execute-extended-call (stream portal name limit)
  "Execute CALL in the statement transaction and resume after its single output row."
  (when (or (extended-portal-call-failed-p portal)
            (and (extended-portal-executed-p portal)
                 (not (extended-portal-returns-rows-p portal))))
    (ereport "55000" "portal \"~a\" cannot be run" name))
  (when (extended-portal-executed-p portal)
    (send-command-complete stream "CALL")
    (return-from execute-extended-call t))
  (let* ((statement (extended-portal-statement portal))
         (*statement-command-start-advance-p* nil)
         (*call-result-format-codes* (extended-portal-result-formats portal))
         (*call-result-column-check* (lambda (columns) (extended-check-result-signature statement columns)))
         (*call-suspend-result-p* (and (extended-portal-returns-rows-p portal) (= limit 1))))
    (with-prepared-statement-bindings (statement
                                       :values (extended-portal-values portal)
                                       :publish-p t)
      (execute-statement stream (list* :bound-call (extended-portal-bound-call portal)
                                       (extended-statement-ast statement))))
    (not *call-suspend-result-p*)))

(defun extended-apply-execute (stream state operation)
  (destructuring-bind (kind name limit) operation
    (declare (ignore kind))
    (setf *extended-execute-keep-deadline-p* nil)
    (let ((portal (gethash name (extended-query-state-portals state))))
      (unless portal (ereport "34000" "portal \"~a\" does not exist" name))
      (unless (extended-statement-ast (extended-portal-statement portal))
        (write-message stream #\I #())
        (setf *extended-execute-keep-deadline-p* t)
        (return-from extended-apply-execute t))
      (publish-extended-portal-activity portal)
      (when (eq (backend-state *backend*) :aborted)
        (ereport "25P02" "current transaction is aborted, commands ignored until end of transaction block"))
      (when (rewind-restricted-sql-session-p)
        (check-rewind-sql-statements (list (extended-statement-ast (extended-portal-statement portal)))))
      (let ((ast (extended-statement-ast (extended-portal-statement portal))))
        (recovery-check-statement ast)
        (when (concurrent-index-ddl-p ast)
          (return-from extended-apply-execute
            (extended-execute-concurrent-index stream state ast))))
      (when (eq (backend-state *backend*) :idle)
        (begin-query-transaction)
        (setf (extended-query-state-implicit-p state) t))
      (let* ((*procedural-wire-portal* (unless (extended-query-state-executed-in-cycle-p state) portal))
             (completed
               (cond
                 ((extended-portal-select-p portal)
                  (let ((*buffered-select-stream* stream))
                    (execute-select-portal stream portal limit)))
                 ((eq :fetch-cursor (getf (extended-statement-ast (extended-portal-statement portal)) :type))
                  (execute-extended-fetch stream portal
                                          (extended-statement-ast (extended-portal-statement portal)) limit))
                 ((eq :show (getf (extended-statement-ast (extended-portal-statement portal)) :type))
                  (execute-extended-show stream portal limit))
                 ((eq :explain (getf (extended-statement-ast (extended-portal-statement portal)) :type))
                  (with-portal-failure-guard
                      ((setf (extended-portal-explain-failed-p portal) t
                             (extended-portal-explain-output portal) nil))
                    (execute-extended-explain stream portal limit)))
                 ((eq :call (getf (extended-statement-ast (extended-portal-statement portal)) :type))
                  (with-portal-failure-guard
                      ((setf (extended-portal-call-failed-p portal) t))
                    (execute-extended-call stream portal name limit)))
                 ((extended-portal-returns-rows-p portal)
                  (extended-execute-dml-portal stream portal limit))
                 (t
                  (when (extended-portal-executed-p portal)
                    (ereport "55000" "portal already executed"))
                  (let* ((statement (extended-portal-statement portal))
                         (ast (extended-statement-ast statement))
                         (*statement-command-start-advance-p* nil))
                    (if (or (extended-catalog-ddl-p ast)
                            (member (getf ast :type) '(:do :copy-from :declare-cursor
                                                       :move-cursor :deallocate :set :reset)))
                        (with-prepared-statement-bindings
                            (statement
                             :values (extended-portal-values portal)
                             :routine-bindings-form
                             (when (eq (getf ast :type) :declare-cursor)
                               (extended-statement-routine-bindings statement)))
                          (prog1 (execute-statement stream ast
                                                    :require-staged-ddl-p (extended-catalog-ddl-p ast))
                            (when *prepared-routine-bindings*
                              (publish-extended-prepared-analysis statement))))
                        (let ((execution (extended-dml-execution-for portal)))
                          (unless execution
                            (ereport "55000" "portal has no initialized DML execution"))
                          (call-with-query-execution-owner
                           (extended-dml-execution-owner execution)
                           (lambda ()
                             (let ((*dml-bound-preparation*
                                     (cons ast (extended-dml-execution-prepared execution))))
                               (call-with-extended-dml-observation
                                execution (lambda () (execute-statement stream ast)))))))))
                  t))))
        (setf (extended-portal-executed-p portal) t
              (extended-query-state-executed-in-cycle-p state) t)
        (when completed
          (incf (backend-command-id *backend*))
          (clear-statement-timeout))
        completed))))

(defun extended-apply-describe (stream state operation)
  (destructuring-bind (kind target name) operation
    (declare (ignore kind))
    (multiple-value-bind (columns returns-rows-p)
        (case target
          (#\S (let ((statement (gethash name (extended-query-state-statements state))))
                 (unless statement (ereport "26000" "prepared statement does not exist"))
                 (when (and (eq (backend-state *backend*) :aborted)
                            (extended-statement-returns-rows-p statement))
                   (ereport "25P02" "current transaction is aborted, commands ignored until end of transaction block"))
                 (with-backend-message (stream #\t response)
                   (payload-push-u16 response (length (extended-statement-types statement)))
                   (loop for type across (extended-statement-types statement)
                         do (payload-push-u32 response
                                              (if (extended-statement-ast statement) (type-oid type) type))))
                 (when (extended-statement-returns-rows-p statement)
                   (with-prepared-statement-bindings (statement :publish-p t)
                     (values (extended-check-result-signature
                              statement (extended-statement-result-columns (extended-statement-ast statement))) t)))))
          (#\P (let ((portal (gethash name (extended-query-state-portals state))))
                 (unless portal (ereport "34000" "portal \"~a\" does not exist" name))
                 (when (and (eq (backend-state *backend*) :aborted) (extended-portal-returns-rows-p portal))
                   (ereport "25P02" "current transaction is aborted, commands ignored until end of transaction block"))
                 (values (extended-portal-result-columns portal) (extended-portal-returns-rows-p portal))))
          (otherwise (ereport "08P01" "invalid describe target")))
      (if returns-rows-p (send-row-description stream columns) (write-message stream #\n #())))))

(defun extended-apply-operation (stream operation payload)
  (let ((state *extended-query-state*))
    (case (first operation)
      (:parse (extended-apply-parse stream state operation))
      (:bind (extended-apply-bind stream state operation payload))
      (:execute (extended-apply-execute stream state operation))
      (:describe (extended-apply-describe stream state operation))
      (:close
       (destructuring-bind (kind target name) operation
         (declare (ignore kind))
         (case target
           (#\S (remhash name (extended-query-state-statements state)))
           (#\P (extended-drop-portal state name))
           (otherwise (ereport "08P01" "invalid close target")))
         (write-message stream #\3 #())))
      (:sync
       ;; Commit retires portals before releasing transaction resources.
       ;; An idle Sync can still have portals to drop after error recovery.
       (cond ((extended-query-state-implicit-p state)
              (let ((commit-p (eq (backend-state *backend*) :in-progress)))
                (when commit-p (commit-transaction))
                (setf (extended-query-state-implicit-p state) nil)
                (unless commit-p (extended-clear-portals-for-backend *backend*))))
             ((eq (backend-state *backend*) :idle)
              (extended-clear-portals-for-backend *backend*))
             ((eq (backend-state *backend*) :in-progress)
              ;; Advance even if the portal was suspended or closed.
              (advance-used-backend-command-id)))
       (setf (extended-query-state-ignore-until-sync state) nil
             (extended-query-state-in-cycle-p state) nil
             (extended-query-state-executed-in-cycle-p state) nil)
       (send-ready-for-query stream (transaction-status-char)))
      (:flush (force-output stream)))))
