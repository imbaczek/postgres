;;;; exec_select_prepare.lisp -- SELECT source and query preparation.

(in-package #:pg)

(defun prepare-catalog-select-source (name alias table offset)
  (if (pg-class-view-definition table)
      (prepare-view-select-source table (sql-relation-base-name name) alias offset)
      (make-select-relation-spec name alias table offset)))

(defun prepare-named-select-source (source alias offset)
  (let ((table (select-table-or-error source)))
    (when *view-source-bindings*
      (setf (gethash source *view-source-bindings*)
            (make-view-relation-reference :oid (pg-class-oid table)
                                          :name (sql-relation-base-name source)
                                          :attributes
                                          (loop for column across (pg-class-columns table)
                                                unless (pg-column-dropped-p column)
                                                  collect (list (pg-column-attnum column)
                                                                (pg-column-name column))))))
    (prepare-catalog-select-source source alias table offset)))

(defun view-relation-scope-table (reference table)
  "Expose definition-time names for surviving attributes at their physical slots."
  (let ((scope-table (copy-pg-class table))
        (columns (pg-class-columns table)))
    (setf (pg-class-columns scope-table)
          (coerce (loop for (attnum name) in (view-relation-reference-attributes reference)
                        for column = (and (<= 1 attnum (length columns))
                                          (aref columns (1- attnum)))
                        when (and column (not (pg-column-dropped-p column)))
                          collect (let ((copy (copy-pg-column column)))
                                    (setf (pg-column-name copy) name)
                                    copy))
                  'vector))
    scope-table))

(defun prepare-select-source (source alias offset &optional preceding-scope)
  "Prepare a FROM namespace entry; callers hold the catalog view lock.
Mark direct scalar function sources through their aliases."
  (let ((definition (cte-source-definition source)))
    (when definition
      (return-from prepare-select-source (make-cte-relation-spec definition alias offset))))
  (if (sql-derived-relation-p source)
      (let* ((query (sql-derived-relation-query source))
             (prepared (prepare-select-internal query
                                                (if (getf query :lateral)
                                                    (let ((scope (copy-select-scope (or preceding-scope (make-select-scope)))))
                                                      ;; At the source's own lexical level, retain the target as a
                                                      ;; forbidden namespace entry for C-compatible 42P10 errors.
                                                      ;; Nested scopes still resolve their own names first.
                                                      (when (and *dml-source-target-scope*
                                                                 (= (car *dml-source-target-scope*) *select-cte-level*))
                                                        (setf (select-scope-relations scope)
                                                              (append
                                                               (mapcar (lambda (relation)
                                                                         (let ((copy (copy-select-relation relation)))
                                                                           (setf (select-relation-lateral-forbidden-p copy) t)
                                                                           copy))
                                                                       (select-scope-relations (cdr *dml-source-target-scope*)))
                                                               (select-scope-relations scope))))
                                                      scope)
                                                    (make-select-scope))))
             (targets (let ((targets (getf prepared :targets))
                            (aliases (getf query :column-aliases)))
                        (when (> (length aliases) (length targets))
                          (ereport "42P10" "table ~s has ~d columns available but ~d columns specified"
                                   alias (length targets) (length aliases)))
                        (loop for target in targets for index from 0
                              collect (if (< index (length aliases))
                                          (let ((copy (copy-list target)))
                                            (setf (getf copy :name) (nth index aliases))
                                            copy)
                                          target))))
             (table (make-pg-class
                     :oid 0 :name (or alias "*SELECT*")
                     :columns (coerce
                               (loop for target in targets for slot from 1
                                     collect (make-pg-column
                                              :name (getf target :name)
                                              :type (getf target :type)
                                              :typmod (getf target :typmod)
                                              :attnum slot))
                               'vector))))
        (list :name alias :alias alias :table table :offset offset
              :width (length targets) :columns (pg-class-columns table)
              :virtual-p t :origins targets :subquery-prepared prepared
              :scalar-function-p
              (and (getf query :from-function)
                   (getf (first (getf prepared :targets)) :scalar-function-p))
              ;; Legality includes unused CTEs; runtime dependencies need only
              ;; the outer frames reached by executable expressions.
              :lateral-reference (and (getf query :lateral)
                                      (prepared-query-lateral-reference-p prepared))
              :lateral-dependent (and (getf query :lateral)
                                      (member 1 (prepared-query-outer-depths prepared)))
              :subquery-plan nil :subquery-logical nil :subquery-physical nil))
      (if (view-relation-reference-p source)
          (let* ((oid (view-relation-reference-oid source))
                 (table (or (find-table-by-oid oid) (lookup-sql-system-relation oid))))
            (unless table
              (ereport "42P01" "view references missing relation with OID ~d"
                       (view-relation-reference-oid source)))
            (list* :scope-table (view-relation-scope-table source table)
                   (prepare-catalog-select-source (view-relation-reference-name source) alias table offset)))
          (prepare-named-select-source source alias offset))))

(defun select-source-scope-relation (source)
  (make-select-relation :name (getf source :name) :alias (getf source :alias)
                        :table (or (getf source :scope-table) (getf source :table))
                        :whole-row-table (and (getf source :scope-table) (getf source :table))
                        :origins (getf source :origins)
                        :scalar-function-p (getf source :scalar-function-p)
                        :identity (ensure-select-source-identity source)
                        :offset (getf source :offset) :width (getf source :width)))

(defun prepare-select (ast)
  "Resolve the complete nested query under one catalog view."
  ;; Clear transient analysis frames only after all nested ownership is resolved.
  (with-write-lock (clear-query-analysis-contexts (prepare-select-internal ast))))

(defun prepare-union-select (ast)
  "Prepare both arms under the caller's catalog view."
  (let* ((*select-cte-level* (1- *select-cte-level*))
         (definition (and *select-recursive-definition*
                          (eq ast (sql-cte-query *select-recursive-definition*))
                          *select-recursive-definition*))
         (left (prepare-select-internal (getf ast :left)))
         (frozen (when definition
                   (freeze-recursive-cte-targets (getf left :targets) (sql-cte-aliases definition))))
         (right (progn
                  (when definition
                    (setf (sql-cte-prepared definition)
                          (list :targets frozen :recursive-cte definition :recursive-placeholder t)))
                  (let ((*select-recursive-worktables*
                          (if definition (cons definition *select-recursive-worktables*)
                              *select-recursive-worktables*)))
                    (prepare-select-internal (getf ast :right))))))
    (when definition (validate-recursive-term-aggregates right))
    (multiple-value-bind (targets coercions)
        ;; Frozen targets describe only the recursive worktable.  UNION must
        ;; still resolve and coerce the original seed, including unknown literals.
        (analyze-union-targets (getf left :targets) (getf right :targets))
      (when (not (eq (getf ast :set-operation) :union-all))
        (let ((target (find-if (lambda (item) (member (getf item :type) '(:json :json-array))) targets)))
          (when target (json-equality-or-order-error (getf target :type) nil))))
      (when definition
        (loop for seed in frozen for target in targets for position from 1
              unless (and (eq (getf seed :type) (getf target :type))
                          (eql (getf seed :typmod) (getf target :typmod)))
                do (ereport "42804" "recursive query ~s column ~d has a different type or typmod overall"
                            (sql-cte-name definition) position)))
      (list :set-operation (getf ast :set-operation) :left left :right right :coercions coercions
            :recursive-cte definition
            :recursive-union-all (eq (getf ast :set-operation) :union-all)
            :targets targets :relations nil
            :order (analyze-union-order (getf ast :order-by) targets)
            :limit (getf ast :limit)))))

(defun prepare-select-internal (ast &optional (parent *select-outer-scope*))
  (let* ((*select-outer-scope* parent)
         (*select-cte-environment* *select-cte-environment*)
         (*select-cte-level* (1+ *select-cte-level*))
         (*select-sublinks* nil)
         (*select-window-functions* (make-array 0 :adjustable t :fill-pointer 0))
         (*select-window-specifications* (make-array 0 :adjustable t :fill-pointer 0))
         (*select-named-windows* (prepare-named-windows (getf ast :windows)))
         (*inside-window-call-p* nil)
         (*window-analysis-targets* nil)
         (*window-key-targets* nil)
         (*defer-group-rewrite-p* t)
         (*select-sublinks-allowed-p* t)
         (*select-analysis-frame*
           (list :parent (and parent (select-scope-analysis-frame parent))
                 :descriptors (make-array 0 :adjustable t :fill-pointer 0)
                 :group-keys nil :kind :from :inside-input nil))
         (*select-aggregate-analysis* *select-analysis-frame*)
         (*inside-aggregate-input-p* nil)
         (*aggregate-order-mode* nil)
         (*select-set-functions-allowed-p* nil)
         (definitions (prepare-with-definitions (getf ast :with) (getf ast :with-recursive)))
         (prepared (%prepare-select-internal ast)))
    (setf (getf prepared :ctes) definitions
          (getf prepared :deferred-window-folding) *cte-definition-analysis-p*)
    (setf (getf prepared :sublinks) (nreverse *select-sublinks*))
    prepared))

(defun having-immutable-function-p (name)
  "Determine whether every signature can be folded in a constant gate."
  (eq (scalar-builtin-family-volatility name) :immutable))

(defun immutable-literal-expression-p (expression)
  "Recognize literal-only expressions with immutable operators and functions."
  (and (consp expression)
       (case (first expression)
         ((:const :bool :scalar-array-const) t)
         ((:binop :any :all :unary :cast :not :is-null :is-bool :join-relabel
                  :and :or :concat :array-length :join-coalesce)
          (every (lambda (position) (immutable-literal-expression-p (nth position expression)))
                 (local-expression-operand-shape (first expression))))
         ((:array :coalesce)
          (every #'immutable-literal-expression-p (second expression)))
         (:case
             (not (some-analyzed-case-operand
                   (lambda (operand) (not (immutable-literal-expression-p operand)))
                   expression)))
         ((:array-subscript :array-slice) nil)
         (:in
          (not (some-analyzed-in-operand
                (lambda (operand) (not (immutable-literal-expression-p operand)))
                expression)))
         (:func
          (and (not (getf (cdddr expression) :routine-oid))
               (having-immutable-function-p (second expression))
               (every #'immutable-literal-expression-p (third expression))))
         (otherwise nil))))

(defun having-gate-skeleton (expression)
  ;; Retain only the immutable expression structure needed for gate folding.
  ;; Opaque leaves own no Vars, scopes or subplan descriptors. Function argument
  ;; skeletons retain constant errors without ever invoking a nonimmutable call.
  (when (immutable-literal-expression-p expression)
    (return-from having-gate-skeleton (copy-tree expression)))
  (case (first expression)
    ((:and :or :concat :array-length :join-coalesce :binop :any :all
      :unary :not :is-null :is-bool :cast :join-relabel :case)
     (map-local-expression-operands #'having-gate-skeleton expression))
    ((:array :coalesce)
     (let ((copy (copy-list expression)))
       (setf (second copy) (mapcar #'having-gate-skeleton (second expression)))
       copy))
    ((:array-slice :array-subscript)
     (map-analyzed-array-access-operands #'having-gate-skeleton expression))
    (:in (map-analyzed-in-operands #'having-gate-skeleton expression))
    (:func
     (if (and (not (getf (cdddr expression) :routine-oid))
              (having-immutable-function-p (second expression)))
         (let ((copy (copy-list expression)))
           (setf (third copy) (mapcar #'having-gate-skeleton (third expression)))
           copy)
         (list :having-opaque (mapcar #'having-gate-skeleton (third expression)))))
    (otherwise '(:having-opaque))))

(defun having-pushdown-safe-p (expression)
  ;; planner.c keeps aggregate, volatile and subplan clauses above grouping.
  (not (some-local-plan-expression
        (lambda (form walk)
          (declare (ignore walk))
          (or (subquery-expression-p form)
              (and (eq (first form) :col) (getf (cddr form) :aggregate-output))
              (cte-volatile-call-p form)))
        expression)))

(defun prepare-having-qualifications (where having group-keys scope)
  ;; Validate grouped references before moving clauses back to the input row.
  ;; Without group keys retain the clause above the implicit global group too:
  ;; filtering all input rows must not create an unwanted output group.
  (let ((remaining nil))
    (dolist (clause (where-conjuncts having))
      (let ((rewritten (rewrite-aggregate-columns clause group-keys scope)))
        (if (having-pushdown-safe-p clause)
            (progn
              (let ((input-clause (copy-tree clause)))
                (setf where (if where
                                (list :and where input-clause :type :bool :typmod -1)
                                input-clause)))
              (unless group-keys (push rewritten remaining)))
            (push rewritten remaining))))
    (values where
            (when remaining
              (reduce (lambda (left right) (list :and left right :type :bool :typmod -1))
                      (nreverse remaining))))))

(defun prepare-select-sources (ast)
  "Resolve the FROM and JOIN sources in order and return their completed scope."
  ;; Resolve all names on one catalog view. Reader registration below protects
  ;; that view from DDL before any heap or index page is scanned.
  (let* ((from-name (getf ast :from))
         (from-alias (getf ast :from-alias))
         (first-source (when from-name (prepare-select-source from-name from-alias 0)))
         (first-table (getf first-source :table))
         (scope (if first-source
                    (select-relation-initial-scope
                     (select-source-scope-relation first-source))
                    (make-select-scope)))
         (relations (when first-source (list first-source)))
         (joins '()))
    (dolist (join-ast (getf ast :joins))
      (let* ((name (getf join-ast :table))
             (alias (getf join-ast :alias))
             (offset (select-scope-width scope))
             (source (prepare-select-source name alias offset scope))
             (relation (select-source-scope-relation source))
             (right-columns (select-relation-columns relation))
             (join-type (getf join-ast :type))
             (using-names (and (getf join-ast :using)
                               (getf join-ast :condition)))
             (pairs (when using-names
                      (using-column-pairs (select-scope-columns scope)
                                          right-columns using-names)))
             (join-scope (extend-select-scope scope relation))
             (qual (progn
                     (when (and (getf source :lateral-reference)
                                (member join-type '(:right :full)))
                       (ereport "42P10" "the combining JOIN type must be INNER or LEFT for a LATERAL reference"))
                     (setf (getf *select-analysis-frame* :kind) :join-on)
                     (cond
                       ((eq join-type :cross) '(:bool t))
                       (using-names (using-join-qual pairs))
                       (t (coerce-boolean-expression
                           (analyze-expr (getf join-ast :condition) join-scope) "JOIN/ON")))))
             (columns (if using-names
                          (using-output-columns
                           (select-scope-columns scope) right-columns
                           using-names pairs join-type)
                          (select-scope-columns join-scope))))
        (setf scope (make-select-scope
                     :relations (select-scope-relations join-scope)
                     :columns columns
                     :width (select-scope-width join-scope)))
        (push (list :type join-type :qual qual :lateral-dependent (getf source :lateral-dependent)
                    :left-width offset
                    :right-width (select-relation-width relation))
              joins)
        (setf relations
              (append relations
                      (list source)))))
    (values first-table scope relations (nreverse joins))))

(defun %prepare-select-internal (ast)
  ;; Group rewrites wait for nested analysis; DISTINCT ordering uses output slots.
  (when (getf ast :set-operation)
    (return-from %prepare-select-internal (prepare-union-select ast)))
  (multiple-value-bind (first-table scope relations joins) (prepare-select-sources ast)
    (let* ((where (progn (setf (getf *select-analysis-frame* :kind) :where)
                         (when (getf ast :where)
                           (coerce-boolean-expression (analyze-expr (getf ast :where) scope) "WHERE"))))
           (where-gate-clauses
             (when (getf ast :having)
               (mapcar #'having-gate-skeleton (where-conjuncts where))))
           (group-keys (progn (setf (getf *select-analysis-frame* :kind) :group-by)
                              (when (getf ast :group-by)
                                (analyze-group-keys (getf ast :group-by) scope (getf ast :targets)))))
           (aggregate-analysis
             (progn
               (setf (getf *select-analysis-frame* :kind) (cond ((getf ast :values-query-p) :values)
                                                                ((getf ast :from-function) :from-function)
                                                                (t :select-target))
                     (getf *select-analysis-frame* :group-keys) group-keys)
               (multiple-value-list
                (analyze-aggregate-targets (getf ast :targets) scope group-keys))))
           (targets (progn
                      (when (getf ast :values-query-p)
                        (dolist (target (first aggregate-analysis))
                          (when (in-unknown-constant-p (getf target :expr))
                            (setf (getf target :expr)
                                  (list :const (second (getf target :expr))
                                        :type :text :typmod -1 :explicit-cast t)
                                  (getf target :type) :text
                                  (getf target :typmod) -1))))
                      (setf *window-analysis-targets* (first aggregate-analysis))
                      (resolve-query-window-specifications scope (first aggregate-analysis))
                      (first aggregate-analysis)))
           (aggregates (third aggregate-analysis))
           (having (progn
                     (setf (getf *select-analysis-frame* :kind) :having)
                     (when (getf ast :having)
                       (coerce-boolean-expression
                        (analyze-expr (getf ast :having) scope) "HAVING"))))
           (having-gate-clauses
             (mapcar #'having-gate-skeleton (where-conjuncts having)))
           (aggregate-p (or group-keys having (plusp (length aggregates))))
           (order (progn
                    (setf (getf *select-analysis-frame* :kind) :order-by)
                    (cond
                      ((getf ast :distinct)
                       (analyze-distinct-order
                        (getf ast :order-by) scope targets aggregate-p group-keys aggregates))
                      (aggregate-p
                       (analyze-aggregate-order
                        (getf ast :order-by) scope targets group-keys aggregates t))
                      (t (analyze-order (getf ast :order-by) scope targets)))))
           (aggregate-p (or aggregate-p (plusp (length aggregates))))
           (order (if aggregate-p (finalize-query-group-expressions targets order group-keys scope (getf ast :distinct))
                      order))
           ;; Keep the analyzed clause boundaries for workload identity.
           (qualification-identity (when (getf ast :having) (cons where having)))
           (having-analysis (multiple-value-list
                             (prepare-having-qualifications where having group-keys scope)))
           (where (first having-analysis))
           (having (second having-analysis))
           (width (if aggregate-p (+ (length group-keys) (length aggregates))
                      (select-scope-width scope)))
           (window-analysis (multiple-value-list
                             (finalize-query-windows targets order group-keys scope aggregate-p width)))
           (order (first window-analysis))
           (width (second window-analysis))
           (limit (getf ast :limit))
           (set-analysis
             (multiple-value-list
              (prepare-select-project-set
               targets order
               (+ width (length *select-window-functions*))
               (getf ast :distinct)))))
      (when (and (getf ast :values-query-p) (third set-analysis))
        (ereport "0A000" "set-returning functions are not allowed in VALUES"))
      (let ((item (find-if (lambda (item) (member (expr-type (car item)) '(:json :json-array)))
                           (second set-analysis))))
        (when item (json-equality-or-order-error (expr-type (car item)) t)))
      (when (getf ast :distinct)
        (let ((target (find-if (lambda (item) (member (getf item :type) '(:json :json-array))) targets)))
          (when target (json-equality-or-order-error (getf target :type) nil))))
      (list* :window-validation-keys
             (when *cte-definition-analysis-p*
               (mapcar (lambda (target) (getf target :expr)) *window-key-targets*))
             :window-keys (third window-analysis)
             :window-unused-key-indices (fourth window-analysis)
             :windows (coerce *select-window-functions* 'list) :window-input-width width
             :table first-table
             :source-relations relations
             :relations relations
             :scope scope
             :targets (first set-analysis) :set-functions (third set-analysis) :distinct (getf ast :distinct)
             :where where :having having :has-having (not (null (getf ast :having)))
             ;; Gate skeletons preserve the two preprocessing boundaries after
             ;; pushdown without retaining Vars or subplan descriptors.
             :where-gate-clauses where-gate-clauses
             :having-gate-clauses having-gate-clauses
             :group-keys group-keys
             :aggregate-p aggregate-p
             :aggregate-count (length aggregates) :aggregates (coerce aggregates 'list)
             :order (second set-analysis)
             :limit limit
             :join-order nil
             :joins joins
             (append (when (getf ast :values-query-p) (list :values-query-p t))
                     (when qualification-identity
                       (list :qualification-identity qualification-identity)))))))
