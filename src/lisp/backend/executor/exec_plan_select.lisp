;;;; exec_plan_select.lisp -- SELECT plan assembly and physical scan admission metadata.

(in-package #:pg)

(defun having-gate-value (expression)
  ;; Return VALUE, KNOWN-P.  Unknown leaves never enter EVAL-EXPR.  Boolean
  ;; absorption can nevertheless establish a constant around an opaque call.
  (when (immutable-literal-expression-p expression)
    (return-from having-gate-value (values (eval-expr expression #()) t)))
  (labels ((constant (value source)
             (list :const value :type (expr-type source) :typmod (expr-typmod source)))
           (fold-operands (mapper)
             (let ((all-known-p t))
               (flet ((fold (operand)
                        (multiple-value-bind (value known) (having-gate-value operand)
                          (if known (constant value operand)
                              (progn (setf all-known-p nil) operand)))))
                 (let ((copy (funcall mapper #'fold expression)))
                   (if all-known-p (values (eval-expr copy #()) t) (values nil nil)))))))
    (case (first expression)
      (:having-opaque
       (dolist (argument (second expression)) (having-gate-value argument))
       (values nil nil))
      ((:and :or)
       (let ((and-p (eq (first expression) :and)))
         (multiple-value-bind (left left-known) (having-gate-value (second expression))
           (when (and left-known (if and-p (null left) (eq left t)))
             (return-from having-gate-value (values left t)))
           (multiple-value-bind (right right-known) (having-gate-value (third expression))
             (cond
               ((and right-known (if and-p (null right) (eq right t)))
                (values right t))
               ((and left-known right-known)
                (values (if and-p (sql-3val-and left right) (sql-3val-or left right)) t))
               (t (values nil nil)))))))
      (:coalesce
       (let ((unknown-p nil))
         (dolist (argument (second expression) (if unknown-p (values nil nil) (values +null+ t)))
           (multiple-value-bind (value known) (having-gate-value argument)
             (cond ((not known) (setf unknown-p t))
                   ((not (eq value +null+))
                    (return-from having-gate-value
                      (if unknown-p (values nil nil) (values value t)))))))))
      (:case
          (let ((unknown-p nil))
            (dolist (branch (second expression))
              (multiple-value-bind (condition known) (having-gate-value (first branch))
                (cond
                  ((not known)
                   (setf unknown-p t)
                   (having-gate-value (second branch)))
                  ((true-p condition)
                   (multiple-value-bind (value value-known) (having-gate-value (second branch))
                     (return-from having-gate-value
                       (if unknown-p (values nil nil) (values value value-known))))))))
            (multiple-value-bind (value known) (having-gate-value (third expression))
              (if unknown-p (values nil nil) (values value known)))))
      ((:not :is-null :is-bool :is-json :cast :join-relabel :unary :binop :any :all
        :concat :array-length :join-coalesce :in)
       (fold-operands #'map-local-expression-operands))
      ((:array-slice :array-subscript)
       (fold-operands #'map-analyzed-array-access-operands))
      ((:array :func)
       (fold-operands
        (lambda (fold form)
          (map-local-expression-operands (lambda (arguments) (mapcar fold arguments)) form))))
      (otherwise (values nil nil)))))

(defun having-input-gate (clauses)
  ;; Keep original WHERE and HAVING preprocessing separate after pushdown.
  ;; Fold skeletons only for queries selected for planning, preserving unused
  ;; WITH definitions.  FALSE stops an AND list; NULL does not.  The second
  ;; value identifies a qualification whose every clause folds to TRUE.
  (let ((gate nil) (all-true-p t))
    (dolist (clause clauses (values gate all-true-p))
      (multiple-value-bind (value known) (having-gate-value clause)
        (unless (and known (true-p value)) (setf all-true-p nil))
        (when (and known (not (true-p value)))
          (setf gate (list :const value :type :bool :typmod -1))
          (unless (eq value +null+)
            (return-from having-input-gate (values gate nil))))))))

(defun view-pushdown-comparison-p (form relation)
  "Recognize comparisons on the view's output that are safe to evaluate twice."
  (and (eq (first form) :binop)
       (member (second form) '("=" "<>" "<" "<=" ">" ">=") :test #'string=)
       (let ((left (first (third form))) (right (first (fourth form))))
         (or (and (eq left :col) (member right '(:col :const :parameter)))
             (and (eq right :col) (member left '(:const :parameter)))))
       (cte-reference-filter-p form relation)))

(defun push-view-reference-filters (prepared)
  "Give eligible view children access to the caller's scan comparisons."
  (when (and (getf prepared :where)
             (every (lambda (join) (member (getf join :type) '(:inner :cross)))
                    (getf prepared :joins))
             (not (cte-expression-volatile-p (getf prepared :where))))
    (dolist (relation (getf prepared :relations))
      (let ((child (getf relation :subquery-prepared)))
        (when (and child (getf child :stored-view-expansion-p)
                   (not (or (getf child :set-operation) (getf child :aggregate-p)
                            (getf child :has-having) (getf child :windows)
                            (getf child :window-keys) (getf child :set-functions)
                            (getf child :distinct) (getf child :limit) (getf child :offset)
                            (getf child :joins) (getf child :order)))
                   (every (lambda (target) (eq (first (getf target :expr)) :col))
                          (getf child :targets))
                   (not (cte-expression-volatile-p (getf child :where))))
          (let ((all-pushed-p t))
            (dolist (qual (where-conjuncts (getf prepared :where)))
              (if (view-pushdown-comparison-p qual relation)
                  (let ((translated (substitute-query-output-columns
                                     qual relation (getf child :targets)))
                        (existing (getf child :where)))
                    (setf (getf child :where)
                          (if existing
                              (list :and existing translated :type :bool :typmod -1)
                              translated)))
                  (setf all-pushed-p nil)))
            ;; Inner and cross joins cannot reintroduce rows rejected by the child.
            (when all-pushed-p
              (setf (getf prepared :where) nil)
              (return))))))))

(defvar *inline-from-sql-set-routines-p* t)

(defun inline-from-sql-set-argument-p (expression)
  "Allow caller expressions that retain their scope in a simple SELECT body."
  (and (not (analyzed-expression-volatile-p expression))
       (not (some-local-plan-expression
             (lambda (form walk)
               (declare (ignore walk))
               (case (first form)
                 (:outer-ref (values nil t))
                 ((:col :whole-row :tableoid :subplan :set-func) t)))
             expression))))

(defun substitute-inline-sql-arguments (prepared arguments)
  "Replace formal parameters without walking the inserted caller expressions."
  (when arguments
    (let ((slots (coerce arguments 'vector)))
      (map-prepared-query-expressions
       (lambda (form depth) (declare (ignore depth)) form)
       prepared 0 (make-hash-table :test #'eq)
       (lambda (form depth)
         (declare (ignore depth))
         (when (eq (first form) :parameter)
           (copy-tree (query-parameter-slot (second form) slots)))))))
  prepared)

(defun inline-from-sql-set-body-volatile-p (prepared)
  "Check every executable root, including the body's order and row counts."
  (visit-prepared-query-local-expressions
   (lambda (expression)
     (when (analyzed-expression-volatile-p expression)
       (return-from inline-from-sql-set-body-volatile-p t)))
   prepared)
  nil)

(defun prepare-inline-from-sql-set (relation)
  "Prepare a scalar SETOF body in the caller's admission domain.
Keep the analyzed FROM call for descriptors, view output, and routine identity."
  (let* ((original (getf relation :subquery-prepared))
         (call (first (getf original :set-functions)))
         (arguments (third call))
         (routine (getf relation :from-set-routine)))
    (when (and *inline-from-sql-set-routines-p* (not *use-portal-routine-catalog*)
               routine (every #'inline-from-sql-set-argument-p arguments))
      (with-write-lock
        (when (eq routine (visible-stored-routine (pg-routine-signature routine)))
          (when (and (eq (pg-routine-language routine) :sql)
                     (pg-routine-returns-set-p routine) (not (pg-routine-strict-p routine))
                     (member (pg-routine-volatility routine) '(:stable :immutable))
                     (= (length arguments) (length (pg-routine-argument-types routine)))
                     (not (eq (pg-routine-result-type routine) :record)))
            (handler-case-noninterrupt
             (let* ((statements (parsed-stored-routine-body routine))
                    (body (first statements)))
               (when (and (null (rest statements)) (eq (getf body :type) :select)
                          (getf body :from)
                          (not (sql-derived-relation-p (getf body :from)))
                          (notany (lambda (key) (getf body key))
                                  '(:with :set-operation :windows)))
                 (let* ((*plpgsql-execution-p* nil)
                        (*sql-routine-parse-context* routine)
                        (*sql-routine-input-collation* (getf (cdddr call) :routine-input-collation))
                        (*select-cte-environment* nil)
                        (*prepared-routine-bindings* nil)
                        (*query-parameter-types* (coerce (pg-routine-argument-types routine) 'vector))
                        (*query-parameter-values* nil)
                        (*reuse-prepared-select-relation-locks-p* nil)
                        (prepared (prepare-select-internal body (make-select-scope)))
                        (sources (getf prepared :relations))
                        (targets (getf prepared :targets)))
                   (when (and (consp sources)
                              (notany (lambda (source) (getf source :virtual-p)) sources)
                              (consp targets) (null (rest targets))
                              (eq (getf (first targets) :type) (pg-routine-result-type routine))
                              (not (or (getf prepared :windows) (getf prepared :set-functions)
                                       (getf prepared :sublinks)))
                              (not (inline-from-sql-set-body-volatile-p prepared)))
                     (clear-query-analysis-contexts
                      (substitute-inline-sql-arguments prepared arguments))))))
             (condition
              (unless (typep condition 'pg-error) (error condition))
              nil))))))))

(defun inline-set-output-unused-p (prepared)
  "Recognize callers of a single source that need its row count but no values."
  (and (null (rest (getf prepared :relations)))
       (notany (lambda (key) (getf prepared key))
               '(:joins :group-keys :has-having :sublinks :set-functions :windows))
       (if (getf prepared :aggregate-p)
           (and (not (expression-contains-column-p (getf prepared :where)))
                (consp (getf prepared :aggregates))
                (every (lambda (aggregate)
                         (and (eq (getf aggregate :kind) :count)
                              (null (getf aggregate :input))
                              (null (getf aggregate :aggregate-sort))
                              (null (getf aggregate :aggregate-filter))))
                       (getf prepared :aggregates)))
           (block unused
             (visit-prepared-query-local-expressions
              (lambda (expression)
                (when (expression-contains-column-p expression)
                  (return-from unused nil)))
              prepared)
             t))))

(defun prune-inline-set-output (body)
  "Retain the scalar slot shape while omitting its unused expression."
  (let ((target (first (getf body :targets))))
    (setf (getf target :expr)
          (list :const +null+ :type (getf target :type) :typmod (getf target :typmod))))
  body)

(defun pull-up-inline-set-sum-input (expression output origin)
  "Replace the sole function column through eager, single-input operations."
  (case (first expression)
    (:col
     (when (and (= (second expression) 1) (eql (getf (cddr expression) :table-oid) (if origin (getf origin :table-oid) 0))
                (eql (getf (cddr expression) :attnum) (if origin (getf origin :attnum) 0))
                (eq (expr-type expression) (expr-type output))
                (eql (expr-collation expression) (expr-collation output)))
       output))
    (:cast
     (let ((child (pull-up-inline-set-sum-input (second expression) output origin)))
       (when child
         (let ((copy (copy-list expression)))
           (setf (second copy) child)
           copy))))
    (:func
     (when (and (member (second expression) '("length" "octet_length") :test #'equal)
                (not (getf (cdddr expression) :routine-signature))
                (consp (third expression)) (null (rest (third expression))))
       (let ((child (pull-up-inline-set-sum-input (first (third expression)) output origin)))
         (when child
           (let ((copy (copy-list expression)))
             (setf (third copy) (list child))
             copy)))))))

(defun pull-up-inline-set-sum (prepared source body)
  "Expose a simple heap projection to an eager SUM without changing its SQL source."
  (let* ((aggregates (getf prepared :aggregates))
         (aggregate (first aggregates))
         (relations (getf body :relations)))
    (when (and (null (rest (getf prepared :relations)))
               (not (getf source :lateral-dependent))
               (notany (lambda (key) (getf prepared key))
                       '(:where :joins :group-keys :distinct :has-having :sublinks
                         :set-functions :windows :ctes))
               (eq (getf aggregate :kind) :sum) (null (rest aggregates))
               (null (getf aggregate :aggregate-sort))
               (null (getf aggregate :aggregate-filter))
               (consp relations) (null (rest relations))
               (notany (lambda (key) (getf body key))
                       '(:joins :group-keys :order :limit :offset :aggregate-p :distinct :has-having))
               (null (prepared-query-outer-depths body)))
      (let ((input (pull-up-inline-set-sum-input (getf aggregate :input)
                                                 (getf (first (getf body :targets)) :expr)
                                                 (when (getf source :ordinary-derived-p)
                                                   (first (getf source :origins))))))
        (when input
          (let ((copy (copy-list prepared))
                (descriptor (copy-list aggregate)))
            (setf (getf descriptor :input) input
                  (getf copy :aggregates) (list descriptor)
                  (getf copy :relations) relations
                  (getf copy :table) (getf body :table)
                  (getf copy :scope) (getf body :scope)
                  (getf copy :where) (getf body :where))
            copy))))))

(defun plain-derived-sum-expression-p (expression)
  "Recognize direct columns and safe scalar projections for eager SUM pull-up."
  (case (first expression)
    (:col t)
    (:concat
     (and (plain-derived-sum-expression-p (second expression))
          (plain-derived-sum-expression-p (third expression))))
    (:cast
     (or (and (eq (expr-type expression) :text)
              (eq (expr-type (second expression)) :varchar)
              (plain-derived-sum-expression-p (second expression)))
         (simple-routine-expression-p expression t t)))
    (otherwise (simple-routine-expression-p expression t t))))

(defun plain-derived-sum-body (source)
  "Recognize a derived heap projection that can be evaluated inside an eager SUM."
  (when (getf source :ordinary-derived-p)
    (let* ((body (getf source :subquery-prepared))
           (targets (getf body :targets))
           (expression (getf (first targets) :expr))
           (base (first (getf body :relations))))
      (when (and (consp targets) (null (rest targets))
                 (plain-derived-sum-expression-p expression)
                 base (not (getf base :virtual-p)) (not (getf base :row-source))
                 (notany (lambda (key) (getf body key))
                         '(:ctes :set-operation :sublinks :set-functions :windows)))
        body))))

(defun normalize-join-negations (qual)
  "Expose catalogued comparisons to join path selection and costing.
As in negate_clause, swap AND and OR under NOT without changing the order
of evaluation. Preserve the original tree if a negator is unavailable."
  (labels ((walk (term invert)
             (case (first term)
               (:not (walk (second term) (not invert)))
               ((:and :or)
                (let ((left (walk (second term) invert))
                      (right (walk (third term) invert)))
                  (if (and (not invert) (eq left (second term)) (eq right (third term)))
                      term
                      (list* (cond ((not invert) (first term))
                                   ((eq (first term) :and) :or)
                                   (t :and))
                             left right (cdddr term)))))
               (otherwise
                (unless invert (return-from walk term))
                (let ((negator (when (eq (first term) :binop)
                                 (sql-catalog-binary-negator
                                  (second term) (expr-type (third term)) (expr-type (fourth term))))))
                  (unless negator (return-from normalize-join-negations qual))
                  (list* :binop negator (cddr term)))))))
    (walk qual nil)))

(defun plan-prepared-select (prepared &key outer-relations physical-only-p
                             &aux (*trigram-planning-context* (or *trigram-planning-context* prepared))
                               (*planner-relation-sizes* nil) (*select-planning-depth* (1+ *select-planning-depth*)))
  "Build child plans without the catalog lock, then flatten their registration.
OUTER-RELATIONS supplies base row counts while costing a dependent LATERAL child.
The resulting scan range retains only the estimated probe count.
Ordinary portals need only the chosen physical tree, including FROM
subqueries and set-operation arms. Inspection and instrumentation still
build full child plans in their own relation domains."
  ;; A false or null gate suppresses input; retain it above grouping when it
  ;; came from HAVING.  An all-true HAVING becomes a canonical true qual.
  (when (getf prepared :has-having)
    (let* ((where-gate (having-input-gate (getf prepared :where-gate-clauses)))
           (having-fold (multiple-value-list
                         (having-input-gate (getf prepared :having-gate-clauses))))
           (having-gate (first having-fold))
           (gate (or where-gate having-gate)))
      (when gate (setf (getf prepared :where) gate))
      (cond (having-gate (setf (getf prepared :having) having-gate))
            ((second having-fold)
             (setf (getf prepared :having) '(:bool t :type :bool :typmod -1))))))
  (when (getf prepared :deferred-window-folding)
    (unless *cte-retain-window-junk-p*
      (setf (getf prepared :window-keys)
            (loop for expression in (getf prepared :window-keys) for index from 0
                  collect (if (member index (getf prepared :window-unused-key-indices))
                              (list :const +null+ :type (expr-type expression)
                                    :typmod (expr-typmod expression))
                              expression))))
    (when *cte-retain-window-junk-p*
      (dolist (expression (getf prepared :window-validation-keys)) (fold-window-key-constant expression)))
    (setf (getf prepared :window-keys) (mapcar #'fold-window-key-constant (getf prepared :window-keys))))
  (plan-query-ctes prepared)
  (when (getf prepared :set-operation)
    (return-from plan-prepared-select (plan-prepared-union prepared physical-only-p)))
  (plan-expression-subqueries prepared)
  (plan-cte-reference-filters prepared)
  (push-view-reference-filters prepared)
  (dolist (relation (getf prepared :relations))
    (when (getf relation :subquery-prepared)
      (let* ((body (prepare-inline-from-sql-set relation))
             (pull-up-body (or body (plain-derived-sum-body relation)))
             (pulled (and pull-up-body (pull-up-inline-set-sum prepared relation pull-up-body))))
        (when pulled
          (return-from plan-prepared-select (plan-prepared-select pulled :physical-only-p physical-only-p)))
        (when (and body
                   (notany (lambda (key) (getf body key)) '(:order :aggregate-p :distinct :has-having))
                   (inline-set-output-unused-p prepared))
          (prune-inline-set-output body))
        (setf (getf relation :subquery-plan)
              (plan-prepared-select (or body (getf relation :subquery-prepared))
                                    :physical-only-p physical-only-p
                                    :outer-relations
                                    ;; Earlier joins, filters or early stops can change the probe count.
                                    (when (and (getf relation :lateral-dependent)
                                               (eq relation (second (getf prepared :relations)))
                                               (null (getf prepared :where))
                                               (null (getf prepared :limit)))
                                      (getf prepared :relations)))))))
  (when (getf prepared :joins)
    (setf (getf prepared :joins)
          (loop for join in (getf prepared :joins)
                for qual = (getf join :qual)
                for normalized = (normalize-join-negations qual)
                collect (if (eq qual normalized) join
                            (let ((copy (copy-list join)))
                              (setf (getf copy :qual) normalized)
                              copy)))))
  (multiple-value-bind (selected-paths alternatives)
      (select-plan-path-candidates prepared :outer-relations outer-relations :physical-only-p physical-only-p)
    (setf (getf prepared :relations)
          (loop for relation in (getf prepared :relations)
                for path in selected-paths for relation-index from 0
                collect (let ((copy (copy-list relation)))
                          (setf (getf copy :path) path
                                (getf copy :environment-width)
                                (select-scope-width (getf prepared :scope)))
                          ;; A partial index can prove part or all of WHERE. A
                          ;; sequential replacement must check the original terms.
                          (when (and (null (rest selected-paths))
                                     (select-scan-path-index path)
                                     (pg-index-predicate (select-scan-path-index path)))
                            (setf (getf copy :fallback-where) (getf prepared :where)))
                          ;; A bounded scan carries its fallback order on the LIMIT.
                          ;; Keep the unbounded order with the relation so it survives
                          ;; rebasing a child plan into its parent's registration.
                          (when (and (null (rest selected-paths))
                                     (select-scan-path-range path)
                                     (select-index-range-ordered-p (select-scan-path-range path))
                                     (not (getf prepared :aggregate-p))
                                     (not (getf prepared :limit)) (getf prepared :order))
                            (setf (getf copy :fallback-order) (getf prepared :order)))
                          (when (and (getf prepared :join-order)
                                     (= relation-index (first (getf prepared :join-order))))
                            (setf (getf copy :join-order-base) t))
                          copy)))
    (let* ((registered (flatten-select-subplans prepared))
           (logical (unless physical-only-p (build-select-plan-tree prepared nil selected-paths)))
           (physical (build-select-plan-tree prepared t selected-paths))
           (alternative-plans (mapcar (lambda (paths) (build-select-plan-tree prepared t paths))
                                      alternatives)))
      (finish-query-plan prepared registered logical physical alternative-plans))))

(defun set-operation-plan-specification (prepared)
  "Match PostgreSQL's available sort and hash strategies for the output keys."
  (let* ((kind (getf prepared :set-operation))
         (keys (mapcar (lambda (target) (getf target :expr)) (getf prepared :targets)))
         (types (mapcar #'expr-type keys))
         (sort-p (some (lambda (type) (member type '(:record :record-array))) types)))
    (when (and sort-p (some #'sql-hash-only-type-p types))
      (ereport "0A000" "could not implement ~a" (sql-set-operation-name kind)
               :detail "Some of the datatypes only support hashing, while others only support sorting."))
    (list kind (if sort-p :sorted :hashed) keys)))

(defun plan-prepared-union (prepared physical-only-p)
  (let* ((relations nil) (logical-arms nil) (physical-arms nil)
                         (kind (getf prepared :set-operation))
                         (spec (when (member kind '(:intersect :intersect-all :except :except-all))
                                 (set-operation-plan-specification prepared))))
    (loop for arm in (list (getf prepared :left) (getf prepared :right))
          for coercions in (getf prepared :coercions)
          for child = (plan-prepared-select arm :physical-only-p physical-only-p)
          for offset = (length relations)
          do (unless physical-only-p
               (push (list coercions (rebase-select-plan-tree (query-plan-logical child) offset))
                     logical-arms))
             (push (list coercions (rebase-select-plan-tree (query-plan-physical child) offset))
                   physical-arms)
             (setf relations (append relations (getf (query-plan-prepared child) :relations))))
    (plan-expression-subqueries prepared)
    (setf relations (append relations (expression-subquery-relations prepared)))
    (labels ((union-tree (arms physical-p)
               (let* ((arms (nreverse arms))
                      (definition (getf prepared :recursive-cte))
                      (tree (if definition
                                (list :recursive-union definition
                                      (second (first arms)) (second (second arms))
                                      (mapcar #'first arms))
                                (if spec (list :set-op spec (list :append arms t)) (list :append arms)))))
                 (when (and (not definition) (eq kind :union))
                   (setf tree (list (select-distinct-plan-kind prepared physical-p)
                                    (select-distinct-keys prepared)
                                    tree)))
                 (finish-select-plan-tree tree prepared physical-p))))
      (finish-query-plan prepared relations (unless physical-only-p (union-tree logical-arms nil))
                         (union-tree physical-arms t) nil))))

(defun plan-select-query (ast)
  "Prepare nested SELECTs together, then choose paths without holding the catalog mutex."
  (plan-prepared-select (prepare-select ast)))

(defun physical-scan-relation (node registered-relations)
  "Resolve the registered table and validate the scan node's relation identity."
  (let* ((relation-index (second node))
         (relation (and (integerp relation-index)
                        (<= 0 relation-index)
                        (nth relation-index registered-relations)))
         (table (and relation (getf relation :table))))
    (unless (and table
                 (integerp (third node))
                 (= (third node) (pg-class-oid table)))
      (error "Physical scan relation does not match its registered table"))
    relation))

(defun physical-index-scan-parameter (node)
  (seventh node))

(defun matching-physical-index-path (node relation)
  "Return the registered index path if it still matches the resolved scan."
  (let ((path (getf relation :path)))
    (when (and path (eq (select-scan-path-kind path) (first node)))
      (ecase (first node)
        (:bitmap-heap-scan
         (when (equal (fourth node) (bitmap-input-plan (select-scan-path-key path))) path))
        ((:index-scan :index-only-scan)
         (let ((index (select-scan-path-index path)))
           (and index (= (pg-index-oid index) (fourth node))
                (= (pg-index-table-oid index) (third node)) path)))))))

(defun checked-physical-index-path (node relation)
  "Require a matching path once admission can no longer downgrade the scan."
  (or (matching-physical-index-path node relation)
      (error "Physical IndexScan has no matching registered index")))

(defun physical-scan-path (node relation)
  "Resolve a registered scan handle and verify it matches the physical node.
Treat the result as read-only. Matching expressions can share the registered path."
  (let ((table (getf relation :table)))
    (unless (and table
                 (integerp (third node))
                 (= (third node) (pg-class-oid table)))
      (error "Physical scan relation does not match its registered table")))
  (case (first node)
    (:seq-scan (make-select-scan-path :kind :seq-scan))
    (:bitmap-heap-scan (checked-physical-index-path node relation))
    ((:index-scan :index-only-scan)
     (let ((path (checked-physical-index-path node relation)))
       (when (and (eq (select-scan-path-qual path) (fifth node))
                  (eq (select-scan-path-key path) (sixth node))
                  (eq (select-scan-path-parameter-expr path) (physical-index-scan-parameter node)))
         (return-from physical-scan-path path))
       (make-select-scan-path :kind (first node)
                              :index (select-scan-path-index path)
                              :qual (fifth node)
                              :key (sixth node)
                              :range (select-scan-path-range path)
                              :parameter-expr (physical-index-scan-parameter node)
                              :selectivity
                              (select-scan-path-selectivity path))))))

(defvar *session-toast-index* nil
  "One verified TOAST index extent per frontend session, initially :COLD.")

(defstruct toast-index-extent
  node token generation incarnation streams pgdata)

(defun toast-index-clean-token (node)
  "A clean primary interval can certify a physical minimum across probes.
No index lease is held at plan preflight, so this cannot depend on the
B-tree branch cache or authorize reading any index contents."
  (let ((token *wal-clean-read-token*))
    (when (and *session-toast-index* *backend-mutex-spins* token
               (eq (car token) *wal-page-cache*) *wal-ready* (not *wal-poisoned*)
               (not *wal-page-batch*) (not *wal-pending-page-publication*)
               (not *wal-pending-page-publication-tail*) (not (recovery-in-progress-p))
               (not (current-relation-replacement node :main))
               (not (smgr-deferred-relation-owner node :main)))
      (cdr token))))

(defun check-plan-toast-index (node)
  "Require at least two visible blocks before taking the ordered index leases.
Remember only successful checks across an unchanged clean interval.
Storage writes, reset and forget advance the generation under SMGR exclusion."
  (let ((token (toast-index-clean-token node))
        (extent *session-toast-index*)
        (generation *smgr-page-generation*))
    (unless (and token (toast-index-extent-p extent)
                 (eql node (toast-index-extent-node extent))
                 (eq token (toast-index-extent-token extent))
                 (eql generation (toast-index-extent-generation extent))
                 (eq *wal-storage-incarnation* (toast-index-extent-incarnation extent))
                 (eq *relation-streams* (toast-index-extent-streams extent))
                 (equal *pgdata* (toast-index-extent-pgdata extent)))
      (when (< (buf-nblocks node) 2)
        (ereport "XX001" "TOAST index is missing"))
      (when (and token (eq token (toast-index-clean-token node))
                 (eql generation *smgr-page-generation*))
        (setf *session-toast-index*
              (make-toast-index-extent :node node :token token :generation generation
                                       :incarnation *wal-storage-incarnation*
                                       :streams *relation-streams* :pgdata *pgdata*)))))
  (values))

(defun query-plan-index-relfilenodes (plan registered-relations)
  "Validate scan handles and return sorted, unique index lease relfilenodes.
Include selected scan indexes and registered TOAST indexes, signalling an error
if a registered TOAST index is missing."
  (map-query-plan-nodes
   (lambda (node)
     (when (member (first node) '(:index-scan :index-only-scan :bitmap-heap-scan))
       (checked-physical-index-path node (physical-scan-relation node registered-relations))))
   (query-plan-physical plan))
  (let ((nodes nil))
    (dolist (relation registered-relations)
      (let ((toast-nodes (getf relation :registered-toast-nodes))
            (path (getf relation :path)))
        (when toast-nodes
          (check-plan-toast-index (second toast-nodes))
          (pushnew (second toast-nodes) nodes))
        (map-selected-index-paths
         (lambda (input)
           ;; Only a suspendable similarity scan is certain to bypass its
           ;; index for the entire query. Work memory can change before open.
           (unless (and *select-can-suspend-p* (trigram-similarity-path-p input))
             (pushnew (pg-index-relfilenode (select-scan-path-index input)) nodes)))
         path)))
    (sort nodes #'<)))

;; Plain vectors use the same representation in memory and in a spill run.
;; Terminal wire sorts can retain only projected values. Other consumers need
;; the row and its origin and presence metadata.
(defstruct (query-sort-item (:type vector)
                            (:constructor make-query-sort-item (sequence keys row)))
  sequence
  keys
  row)

(defstruct (query-sort-item-with-metadata
            (:type vector)
            (:include query-sort-item)
            (:constructor make-query-sort-item-with-metadata (sequence keys row origins presence)))
  origins
  presence)

(declaim (inline query-sort-item-key))
