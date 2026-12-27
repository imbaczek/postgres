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

(defun prepared-from-set-routine (prepared)
  "Capture the selected descriptor for a scalar SETOF source under the catalog lock."
  (let* ((calls (getf prepared :set-functions))
         (call (first calls))
         (options (cdddr call))
         (signature (and (null (rest calls)) (eq (first call) :set-func)
                         (getf options :materialize-routine-set-p)
                         (getf options :routine-signature)))
         (routine (when signature (visible-stored-routine signature))))
    (when (and routine (eql (pg-routine-oid routine) (getf options :routine-oid)))
      routine)))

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
             (ordinality (getf query :ordinality))
             (targets (let ((targets (getf prepared :targets))
                            (aliases (getf query :column-aliases)))
                        (when ordinality
                          (setf targets
                                (append targets (list (list :name "ordinality" :type :int8 :typmod -1
                                                            :table-oid 0 :attnum 0)))))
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
                               'vector)))
             (scalar-function-p (and (not ordinality) (getf query :from-function)
                                     (getf (first (getf prepared :targets)) :scalar-function-p))))
        (list :name alias :alias alias :table table :offset offset
              :width (length targets) :columns (pg-class-columns table)
              :virtual-p t :origins targets :subquery-prepared prepared
              :ordinary-derived-p (not (or (getf query :from-function) (getf query :values-rows)))
              :ordinality ordinality
              :default-scroll-scan (or (getf query :from-function) (getf query :values-rows))
              :scalar-function-p scalar-function-p
              :from-set-routine (when scalar-function-p (prepared-from-set-routine prepared))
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
            (open-select-relation (observe-prepared-relation oid table))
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

(defun prepare-select (ast &optional capture-routine-map-p)
  "Resolve the complete nested query under one catalog view.
Capture mode :EXPLAIN returns the routine map without attaching it to the backend."
  (with-write-lock
    (let* ((*use-portal-routine-catalog* (or capture-routine-map-p *use-portal-routine-catalog*))
           (bindings *prepared-routine-bindings*)
           (relations (and bindings (prepared-routine-bindings-relations bindings))))
      ;; A saved query opens its dependencies before validating cached literals.
      (when (and bindings
                 (or (not (prepared-virtual-relation-reads-held-p bindings))
                     (and relations
                          (loop for observation being the hash-values of relations
                                  thereis (not (transaction-select-relation-held-p (car observation)))))))
        (accept-relation-catalog-changes))
      (refresh-prepared-routine-bindings)
      (let ((*reuse-prepared-select-relation-locks-p*
              (and bindings (eq bindings *prepared-routine-bindings*)
                   (or relations (prepared-routine-bindings-virtual-relation-reads bindings)))))
        (values (clear-query-analysis-contexts (prepare-select-internal ast))
                (when capture-routine-map-p
                  (let ((transaction (backend-catalog-transaction *backend*))
                        (committed (database-routines (current-database))))
                    (unless (or (eq capture-routine-map-p :explain)
                                (backend-portal-routine-catalog *backend*))
                      (setf (backend-portal-routine-catalog *backend*) committed))
                    ;; Opening a relation can advance the backend's accepted map
                    ;; during preparation. Overlay this transaction's own changes.
                    (let ((accepted (or (backend-portal-routine-catalog *backend*) committed)))
                      (if (and transaction
                               (loop for key being the hash-keys of (catalog-transaction-names transaction)
                                       thereis (eq (car key) :routine)))
                          (catalog-transaction-merged-name-map transaction :routine accepted)
                          accepted)))))))))

(defun row-count-references-local-row-p (expression)
  "Recognize references to the query whose row count is being set."
  (some-local-plan-expression
   (lambda (node walk)
     (case (first node)
       ((:col :whole-row :tableoid) t)
       (:outer-ref (values nil t))
       (:subplan
        (let ((descriptor (second node)))
          (or (funcall walk (sql-subplan-test descriptor))
              (block local-reference
                (visit-prepared-query-expressions
                 (lambda (part depth)
                   (when (and (eq (first part) :outer-ref) (= (second part) depth))
                     (return-from local-reference t)))
                 (sql-subplan-prepared descriptor) 1)
                nil))))))
   expression))

(defun prepare-select-row-count (limit clause &optional scope with-ties-p)
  "Keep literal counts available to the planner and assign other counts to bigint."
  (unless (consp limit) (return-from prepare-select-row-count limit))
  (when (and with-ties-p (eq (first limit) :const) (eq (second limit) +null+))
    (ereport "2201W" "row count cannot be null in FETCH FIRST ... WITH TIES clause"))
  (let* ((sign (and (eq (first limit) :unary)
                    (member (second limit) '("+" "-") :test #'equal)))
         (literal (if sign (third limit) limit))
         (value (case (first literal)
                  (:const (when (integerp (second literal)) (second literal)))
                  (:numeric-literal
                   (sql-numeric-rounded-coefficient (sql-numeric-input (second literal)) 0)))))
    (when value
      (return-from prepare-select-row-count (if (equal (first sign) "-") (- value) value))))
  (let* ((scope (or scope (when *select-outer-scope*
                            (make-select-scope :parent *select-outer-scope*))))
         (frame *select-analysis-frame*)
         (previous-kind (getf frame :kind))
         (*select-set-functions-allowed-p* nil)
         (expression
           (unwind-protect
                (progn
                  (when frame (setf (getf frame :kind) :row-count))
                  (or (analyze-common-type-input limit scope t)
                      (resolve-deferred-query-parameter limit :int8 scope)))
             (when frame (setf (getf frame :kind) previous-kind))))
         (type (expr-type expression))
         (count (cond ((or (in-unknown-constant-p expression) (eq type :int8))
                       (coerce-common-expression expression :int8))
                      ((sql-assignment-coercion-p type :int8)
                       (list :cast expression :type :int8 :typmod -1))
                      (t (ereport "42804" "argument of ~a must be type bigint" clause)))))
    (when (row-count-references-local-row-p count)
      (ereport "42P10" "argument of ~a must not contain variables" clause))
    count))

(defun prepare-union-select (ast)
  "Prepare both arms under the caller's catalog view."
  (let* ((*select-cte-level* (1- *select-cte-level*))
         (definition (and *select-recursive-definition*
                          (eq ast (sql-cte-query *select-recursive-definition*))
                          *select-recursive-definition*))
         (left (prepare-select-internal
                (if definition (getf ast :left)
                    (list* :defer-set-output t (getf ast :left)))))
         (frozen (when definition
                   (freeze-recursive-cte-targets (getf left :targets) (sql-cte-aliases definition))))
         (right (progn
                  (when definition
                    (setf (sql-cte-prepared definition)
                          (list :targets frozen :recursive-cte definition :recursive-placeholder t)))
                  (let ((*select-recursive-worktables*
                          (if definition (cons definition *select-recursive-worktables*)
                              *select-recursive-worktables*)))
                    (prepare-select-internal
                     (list* :defer-set-output t (getf ast :right)))))))
    (when definition (validate-recursive-term-aggregates right))
    (multiple-value-bind (targets coercions)
        ;; Frozen targets describe only the recursive worktable.  UNION must
        ;; still resolve and coerce the original seed, including unknown literals.
        (analyze-union-targets (getf left :targets) (getf right :targets)
                               (getf ast :set-operation))
      (when (not (eq (getf ast :set-operation) :union-all))
        (dolist (target targets)
          (require-sql-equality-operator (getf target :type))))
      (when definition
        (loop for seed in frozen for target in targets for position from 1
              for seed-collation = (expr-collation (set-operation-collation-input seed))
              for result-collation = (expr-collation (getf target :expr))
              do (unless (and (eq (getf seed :type) (getf target :type))
                              (eql (getf seed :typmod) (getf target :typmod)))
                   (ereport "42804" "recursive query ~s column ~d has a different type or typmod overall"
                            (sql-cte-name definition) position))
                 (unless (= seed-collation result-collation)
                   (ereport "42P21"
                            "recursive query ~s column ~d has collation ~a in non-recursive term but collation ~a overall"
                            (sql-cte-name definition) position
                            (sql-collation-display-name seed-collation)
                            (sql-collation-display-name result-collation)
                            :hint "Use the COLLATE clause to set the collation of the non-recursive term."))))
      (list :set-operation (getf ast :set-operation) :left left :right right :coercions coercions
            :recursive-cte definition
            :recursive-union-all (eq (getf ast :set-operation) :union-all)
            :targets targets :relations nil
            :order (analyze-union-order (getf ast :order-by) targets)
            :with-ties-p (getf ast :with-ties-p)
            :offset (prepare-select-row-count (getf ast :offset) "OFFSET")
            :limit (prepare-select-row-count (getf ast :limit) "LIMIT" nil (getf ast :with-ties-p))))))

(defun prepare-select-internal (ast &optional (parent *select-outer-scope*))
  (let* ((*select-outer-scope* parent)
         (*select-cte-environment* *select-cte-environment*)
         (*select-cte-level* (1+ *select-cte-level*))
         (*select-sublinks* nil)
         (*select-window-functions* (make-array 0 :adjustable t :fill-pointer 0))
         (*select-window-specifications* (make-array 0 :adjustable t :fill-pointer 0))
         (*select-named-windows* (getf ast :windows))
         (*inside-window-specification-p* nil)
         (*window-key-targets* nil)
         (*defer-group-rewrite-p* t)
         (*select-sublinks-allowed-p* t)
         (*select-analysis-frame*
           (list :parent (and parent (select-scope-analysis-frame parent))
                 :descriptors (make-array 0 :adjustable t :fill-pointer 0)
                 :group-keys nil :kind :from :inside-input nil
                 :group-layout-pending (not (null (getf ast :group-by)))
                 :pending-aggregate-refs nil))
         (*select-aggregate-analysis* *select-analysis-frame*)
         (*inside-aggregate-input-p* nil)
         (*aggregate-order-mode* nil)
         (*select-set-functions-allowed-p* nil)
         (definitions (prepare-with-definitions (getf ast :with) (getf ast :with-recursive)))
         (prepared (%prepare-select-internal ast)))
    (setf (getf prepared :ctes) definitions
          (getf prepared :deferred-window-folding) *cte-definition-analysis-p*)
    (when (getf ast :with-recursive)
      (setf (getf prepared :with-recursive) t))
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
         ((:binop :any :all :unary :cast :not :is-null :is-bool :is-json :join-relabel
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
      :unary :not :is-null :is-bool :is-json :cast :join-relabel :case)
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

(defun lateral-references-join-left-p (source prefix-count prefix-width)
  "Recognize references to the immediate join left side, excluding previous comma items."
  (when (getf source :lateral-reference)
    (or (zerop prefix-count)
        (prepared-query-lateral-reference-p
         (getf source :subquery-prepared)
         (lambda (expression)
           (some-local-plan-expression
            (lambda (form walk)
              (declare (ignore walk))
              (case (first form)
                (:col (> (second form) prefix-width))
                (:whole-row (>= (getf (cdddr form) :source-index) prefix-count))
                (:tableoid (>= (getf (cddr form) :source-index) prefix-count))))
            expression))))))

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
         (joins '())
         (prefix-source-count 0)
         (prefix-width 0)
         (prefix-columns nil)
         (prefix-system-columns nil))
    (when (getf ast :only) (nconc first-source (list :only t)))
    (dolist (join-ast (getf ast :joins))
      (when (getf join-ast :from-item-start)
        (setf prefix-source-count (length relations)
              prefix-width (select-scope-width scope)
              prefix-columns (select-scope-columns scope)
              prefix-system-columns (select-scope-system-column-relations scope)))
      (let* ((name (getf join-ast :table))
             (alias (getf join-ast :alias))
             (offset (select-scope-width scope))
             (source (prepare-select-source name alias offset scope))
             (relation (select-source-scope-relation source))
             (right-columns (select-relation-columns relation))
             (join-type (getf join-ast :type))
             (using-names (and (getf join-ast :using)
                               (getf join-ast :condition)))
             (join-scope (extend-select-scope scope relation))
             (grouped-p (and (plusp prefix-source-count)
                             (not (getf join-ast :from-item-start))))
             (left-columns (nthcdr (length prefix-columns) (select-scope-columns scope)))
             (pairs (when using-names
                      (using-column-pairs left-columns right-columns using-names)))
             (qual (progn
                     (when (and (member join-type '(:right :full))
                                (lateral-references-join-left-p source prefix-source-count prefix-width))
                       (ereport "42P10" "the combining JOIN type must be INNER or LEFT for a LATERAL reference"))
                     (setf (getf *select-analysis-frame* :kind) :join-on)
                     (cond
                       ((eq join-type :cross) '(:bool t))
                       (using-names (using-join-qual pairs))
                       (t (analyze-boolean-operand
                           (getf join-ast :condition)
                           (if grouped-p
                               (make-select-scope
                                :relations (nthcdr prefix-source-count (select-scope-relations join-scope))
                                :system-column-relations
                                (set-difference (select-scope-system-column-relations join-scope)
                                                prefix-system-columns :test #'eq)
                                :columns (append left-columns right-columns)
                                :source-index-base prefix-source-count
                                :width (select-scope-width join-scope))
                               join-scope)
                           "JOIN/ON")))))
             (columns (if using-names
                          (append prefix-columns
                                  (using-output-columns left-columns right-columns
                                                        using-names pairs join-type))
                          (select-scope-columns join-scope))))
        (setf scope (make-select-scope
                     :relations (select-scope-relations join-scope)
                     :system-column-relations (if (getf join-ast :from-item-start)
                                                  (select-scope-system-column-relations join-scope)
                                                  prefix-system-columns)
                     :columns columns
                     :width (select-scope-width join-scope)))
        (push (list :type join-type :qual qual :using-names using-names
                    :from-item-start (getf join-ast :from-item-start)
                    :lateral-dependent (getf source :lateral-dependent)
                    :left-width offset
                    :right-width (select-relation-width relation))
              joins)
        (when (getf join-ast :only) (nconc source (list :only t)))
        (setf relations
              (append relations
                      (list source)))))
    (values first-table scope relations (nreverse joins))))

(defun coerce-values-row-targets (rows)
  "Resolve each VALUES column across all rows before choosing any append types."
  (let ((columns (make-array (length (getf (first rows) :targets)) :initial-element nil)))
    (dolist (row rows)
      (loop for target in (getf row :targets) for index from 0
            do (push target (aref columns index))))
    (loop for reversed across columns
          for column = (nreverse reversed)
          for expressions = (mapcar (lambda (target) (getf target :expr)) column)
          for type = (common-expression-type expressions "VALUES")
          for coerced = (loop for expression in expressions
                              for parameter = (pending-common-type-parameter expression)
                              collect (if parameter
                                          (resolve-deferred-query-parameter parameter type nil)
                                          (coerce-common-expression expression type)))
          for typmod = (common-expression-typmod coerced)
          collect (if (plusp (sql-type-collation-oid type))
                      (or (merge-expression-collations coerced) (sql-type-collation-oid type))
                      0)
          do (loop for target in column for expression in coerced
                   do (setf (getf target :expr) expression
                            (getf target :type) type
                            (getf target :typmod) typmod)
                      (nconc target (list :values-common-type-p t))))))

(defun prepare-multi-row-values (ast)
  "Use the existing append plan for VALUES rows with a common output descriptor.
Unlike UNION, VALUES resolves types across the whole column at once."
  (let* ((*select-cte-level* (1- *select-cte-level*))
         (rows (mapcar (lambda (row)
                         (prepare-select-internal
                          (list :type :select :values-query-p t :defer-values-coercion t
                                :targets (values-row-targets row))))
                       (getf ast :values-rows)))
         (collations (coerce-values-row-targets rows)))
    ;; A balanced tree preserves source row order without nesting one level per row.
    (labels ((append-rows (remaining count)
               (if (= count 1)
                   (values (first remaining) (rest remaining))
                   (let ((left-count (floor count 2)))
                     (multiple-value-bind (left tail) (append-rows remaining left-count)
                       (multiple-value-bind (right rest) (append-rows tail (- count left-count))
                         (multiple-value-bind (targets coercions)
                             (analyze-union-targets (getf left :targets) (getf right :targets))
                           (values (list :set-operation :union-all :left left :right right
                                         :coercions coercions :targets targets :relations nil)
                                   rest))))))))
      (let* ((prepared (append-rows rows (length rows)))
             (targets (getf prepared :targets))
             (scope (make-select-scope
                     :width (length targets)
                     :columns (loop for target in targets
                                    collect (make-select-column
                                             :name (getf target :name) :expr (getf target :expr)
                                             :type (getf target :type) :typmod (getf target :typmod))))))
        (loop for target in targets for oid in collations
              unless (= oid (sql-type-collation-oid (getf target :type)))
                do (nconc target (list :collation-oid oid)))
        (setf (getf *select-analysis-frame* :kind) :order-by
              (getf prepared :order) (analyze-order (getf ast :order-by) scope targets)
              (getf prepared :offset) (prepare-select-row-count (getf ast :offset) "OFFSET")
              (getf prepared :limit) (prepare-select-row-count (getf ast :limit) "LIMIT" nil (getf ast :with-ties-p))
              (getf prepared :with-ties-p) (getf ast :with-ties-p))
        prepared))))

(defun prepare-select-order (ast scope targets aggregate-p aggregates)
  "Analyze ORDER BY and check comparison operators before GROUP BY."
  (setf (getf *select-analysis-frame* :kind) :order-by)
  (let ((record-positions-p (not (null (getf ast :distinct-on)))))
    (multiple-value-bind (order positions)
        (if aggregate-p
            (analyze-aggregate-order (getf ast :order-by) scope targets nil aggregates t
                                     record-positions-p)
            (analyze-order (getf ast :order-by) scope targets record-positions-p))
      (dolist (item order)
        (require-sort-group-collation (car item) t)
        (require-sql-ordering-operator (expr-type (car item))))
      (values order positions))))

(defun prepare-select-group-layout (ast scope targets unresolved order)
  "Resolve GROUP BY in its own clause context and complete aggregate offsets."
  (when (getf ast :group-by)
    (let ((kind (getf *select-analysis-frame* :kind)))
      (setf (getf *select-analysis-frame* :kind) :group-by)
      (prog1 (install-aggregate-group-layout
              *select-analysis-frame*
              (analyze-group-keys (getf ast :group-by) scope (getf ast :targets)
                                  targets unresolved order))
        (setf (getf *select-analysis-frame* :kind) kind)))))

(defun analyze-select-distinct-on (expressions scope targets order &optional order-positions)
  "Resolve DISTINCT ON keys and return them, the complete order, and unique-key slots."
  (let* ((*aggregate-order-mode* :allow-new)
         (*select-set-functions-allowed-p* t)
         (order-targets (append targets (mapcar (lambda (item) (list :expr (car item))) order))))
    (flet ((key-ref (expression position)
             (cons (or position
                       (position expression targets :key (lambda (target) (getf target :expr))))
                   expression))
           (same-key-p (left right)
             ;; SQL92 references identify a target slot, even if expressions are equal.
             (if (or (car left) (car right))
                 (eql (car left) (car right))
                 (distinct-on-expression-equal-p (cdr left) (cdr right))))
           (invalid-prefix ()
             (ereport "42P10" "SELECT DISTINCT ON expressions must match initial ORDER BY expressions")))
      (let* ((keys (loop for raw in expressions
                         collect (multiple-value-bind (position found-p)
                                     (selected-order-target-position (list :expr raw) targets "DISTINCT ON")
                                   (key-ref (if found-p (getf (nth position targets) :expr)
                                                (analyze-order-expression raw scope order-targets
                                                                          #'distinct-on-expression-equal-p))
                                            position))))
             (remaining (remove-duplicates keys :test #'same-key-p :from-end t))
             (indices nil)
             (sort-positions nil)
             (skipped-p nil))
        (loop for item in order
              for slot from 0
              for positions = order-positions then (cdr positions)
              for key = (key-ref (car item) (car positions))
              do (push (car key) sort-positions)
                 (if (find key keys :test #'same-key-p)
                     (progn
                       (when skipped-p (invalid-prefix))
                       (when (find key remaining :test #'same-key-p)
                         (push slot indices)
                         (setf remaining (remove key remaining :test #'same-key-p))))
                     (progn
                       (when remaining (invalid-prefix))
                       (setf skipped-p t))))
        (dolist (entry keys)
          (require-sort-group-collation (cdr entry) t)
          (require-sql-equality-operator (expr-type (cdr entry))))
        (let* ((hash-p (some (lambda (entry) (member (expr-type (cdr entry)) '(:xid :xid-array)))
                             remaining))
               (suffix (loop for entry in remaining
                             for slot from (length order)
                             for key = (cdr entry)
                             do (unless hash-p (require-sql-ordering-operator (expr-type key)))
                                (push slot indices)
                             collect (cons key nil))))
          (when (and hash-p (some (lambda (entry) (eq (expr-type (cdr entry)) :record)) keys))
            (ereport "0A000" "could not implement DISTINCT"
                     :detail "Some of the datatypes only support hashing, while others only support sorting."))
          (values (mapcar #'cdr keys) (append order suffix) (nreverse indices)
                  (nconc (nreverse sort-positions) (mapcar #'car remaining)) (not (null hash-p))))))))

(defun prepare-select-distinct-order (distinct-p targets order)
  (when distinct-p
    (prog1 (project-distinct-order order targets)
      (dolist (target targets)
        (require-sort-group-collation (getf target :expr) t))
      (dolist (target targets)
        (require-sql-equality-operator (getf target :type))))))

(defun finalize-single-values-row-targets (targets)
  "Resolve unknowns and expose each output collation at implicit strength."
  (dolist (target targets)
    (let ((expression (getf target :expr)))
      (when (in-unknown-constant-p expression)
        (setf expression
              (inherit-expression-collation
               (list :const (second expression) :type :text :typmod -1 :explicit-cast t)
               (list expression))
              (getf target :expr) expression
              (getf target :type) :text
              (getf target :typmod) -1))
      (multiple-value-bind (oid explicit-p) (expr-collation expression)
        (when explicit-p
          (nconc target (list :collation-oid oid))))))
  targets)

(defun prepare-select-targets (ast scope)
  "Identify the target context and the coercion policy before any WHERE analysis."
  (setf (getf *select-analysis-frame* :kind)
        (cond ((getf ast :values-query-p) :values)
              ((getf ast :from-function) :from-function)
              (t :select-target)))
  (analyze-aggregate-targets (getf ast :targets) scope nil
                             (cond ((getf ast :defer-values-coercion) :common-type)
                                   ((getf ast :values-query-p) :text)
                                   ((getf ast :defer-set-output) :set-arm)
                                   ((not (getf ast :from-function)) :text))))

(defun prepare-select-where (ast scope)
  "Analyze the WHERE condition in its own clause context."
  (when (getf ast :where)
    (let ((target-kind (getf *select-analysis-frame* :kind)))
      (setf (getf *select-analysis-frame* :kind) :where)
      (unwind-protect (analyze-boolean-operand (getf ast :where) scope "WHERE")
        (setf (getf *select-analysis-frame* :kind) target-kind)))))

(defun %prepare-select-internal (ast)
  ;; Group rewrites wait for nested analysis; DISTINCT ordering uses output slots.
  (when (getf ast :values-rows)
    (return-from %prepare-select-internal (prepare-multi-row-values ast)))
  (when (getf ast :set-operation)
    (return-from %prepare-select-internal (prepare-union-select ast)))
  (multiple-value-bind (first-table scope relations joins) (prepare-select-sources ast)
    (let* ((aggregate-analysis (multiple-value-list (prepare-select-targets ast scope)))
           (where (prepare-select-where ast scope))
           (where-gate-clauses
             (when (getf ast :having)
               (mapcar #'having-gate-skeleton (where-conjuncts where))))
           (targets (if (and (getf ast :values-query-p) (not (getf ast :defer-values-coercion)))
                        (finalize-single-values-row-targets (first aggregate-analysis))
                        (first aggregate-analysis)))
           (aggregates (third aggregate-analysis))
           (having (progn
                     (setf (getf *select-analysis-frame* :kind) :having)
                     (when (getf ast :having)
                       (analyze-boolean-operand (getf ast :having) scope "HAVING"))))
           (having-gate-clauses
             (mapcar #'having-gate-skeleton (where-conjuncts having)))
           (aggregate-p (or (getf ast :group-by) having (plusp (length aggregates))))
           (order-positions nil)
           (order (multiple-value-bind (keys positions)
                      (prepare-select-order ast scope targets aggregate-p aggregates)
                    (setf order-positions positions)
                    keys))
           (group-keys (prepare-select-group-layout ast scope targets (fourth aggregate-analysis) order))
           (distinct-on (getf ast :distinct-on))
           (plain-distinct-p (and (getf ast :distinct) (not distinct-on)))
           (explicit-order-count (when distinct-on (length order)))
           (distinct-on-analysis
             (when distinct-on
               (multiple-value-list
                (analyze-select-distinct-on distinct-on scope targets order order-positions))))
           (distinct-order (prepare-select-distinct-order plain-distinct-p targets order))
           (order (if distinct-on (second distinct-on-analysis) order))
           (offset (prepare-select-row-count (getf ast :offset) "OFFSET" scope))
           (limit (prepare-select-row-count (getf ast :limit) "LIMIT" scope (getf ast :with-ties-p)))
           (named-windows nil)
           (aggregate-p (progn
                          (when (or *select-named-windows* (plusp (length *select-window-functions*)))
                            (setf (getf *select-analysis-frame* :kind) :window)
                            (setf named-windows
                                  (resolve-query-window-specifications scope targets order group-keys)))
                          (or aggregate-p (plusp (length aggregates)))))
           (order (if plain-distinct-p distinct-order order))
           (order (if aggregate-p
                      (progn
                        (loop for descriptor across aggregates
                              when (getf descriptor :direct-args)
                                do (setf (getf descriptor :direct-args)
                                         (mapcar (lambda (expression) (rewrite-aggregate-columns expression group-keys scope t))
                                                 (getf descriptor :direct-args))))
                        (finalize-query-group-expressions
                         targets order group-keys scope plain-distinct-p *window-key-targets*))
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
           (ordinality-call
             (when (getf ast :ordinality)
               (let ((expression (getf (first targets) :expr)))
                 (if (eq (first expression) :record-field)
                     (second expression)
                     expression))))
           (set-analysis
             (multiple-value-list
              (prepare-select-project-set
               targets order
               (+ width (length *select-window-functions*))
               plain-distinct-p (fourth distinct-on-analysis)))))
      (loop for (_ . parameter) in (fourth aggregate-analysis)
            do (resolve-deferred-query-parameter parameter :text scope))
      (when (and (getf ast :values-query-p) (third set-analysis))
        (ereport "0A000" "set-returning functions are not allowed in VALUES"))
      (list* :window-validation-keys
             (when (or *cte-definition-analysis-p*
                       (and *select-outer-scope* *select-named-windows*))
               (mapcar (lambda (target) (getf target :expr)) *window-key-targets*))
             :ordinality-call ordinality-call
             :named-windows named-windows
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
             :limit limit :offset offset :with-ties-p (getf ast :with-ties-p)
             :join-order nil
             :joins joins
             (append (when distinct-on
                       (list :distinct-on-indices (third distinct-on-analysis)
                             :explicit-order-count explicit-order-count))
                     (when (fifth distinct-on-analysis) (list :distinct-on-hash-p t))
                     (when (getf ast :values-query-p) (list :values-query-p t))
                     (when qualification-identity
                       (list :qualification-identity qualification-identity)))))))
