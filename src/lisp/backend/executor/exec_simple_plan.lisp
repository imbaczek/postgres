;;;; Simple query templates for literal DML and point or range scans.

(in-package #:pg)

(defvar *simple-dml-cache* nil
  "One literal mutation template per frontend loop, or NIL outside a connection.")

(defvar *simple-query-statement* nil
  "The parsed statement being dispatched, excluding nested DML by identity.")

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
