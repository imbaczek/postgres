;;;; subselect.lisp -- expression subqueries, query boundaries and parameters.
(in-package #:pg)

(defvar *select-outer-scope* nil)

(defvar *select-analysis-frame* nil)

(defvar *defer-group-rewrite-p* nil)

(defvar *select-sublinks* nil)

(defvar *analyzing-call-arguments-p* nil
  "Whether expression analysis is resolving arguments to a CALL statement.")

(defvar *select-sublinks-allowed-p* nil)

(defvar *subquery-execution-active-p* nil)

(defvar *subquery-result-cache* nil)

(defvar *subquery-registered-relations* nil)

(defvar *subquery-outer-frames* nil)

(defvar *subquery-output-value* nil)


(defvar *subquery-instrumentation-depth* 0)

(defun immediate-outer-column (expression)
  "Return a plain column from the immediately enclosing parameter frame."
  (when (and (eq (first expression) :outer-ref) (eql (second expression) 1)
             (eq (first (third expression)) :col))
    (third expression)))

(defun subquery-default-name (expression)
  (cond ((eq (first expression) :cast) (subquery-default-name (second expression)))
        ((subquery-expression-p expression)
         (let ((name (getf (cddr expression) :result-name)))
           (unless (equal name "?column?") name)))))

(defstruct sql-expression-key
  ;; Immutable signature data is opaque to walkers, not an executable expression.
  value)

(defstruct sql-subplan
  ;; DEPTHS describes outer-frame dependencies. GROUPED-CONTEXTS records scopes
  ;; already rewritten to group output slots, avoiding a second slot rewrite.
  kind prepared plan test depths grouped-contexts)

(defun where-conjuncts (where)
  "Collect the top-level AND terms in order, copying only the result spine.
SQL parses long conjunctions left-to-right. Recur on the left in tail position."
  (labels ((prepend (node tail)
             (declare (type list node tail))
             (cond ((null node) tail)
                   ((eq (first node) :and)
                    (prepend (second node) (prepend (third node) tail)))
                   (t (cons node tail)))))
    (prepend where nil)))

(defun and-qual (left right)
  "Extend an optional predicate with an analyzed Boolean condition."
  (if left (list :and left right :type :bool :typmod -1) right))

(defun conjoin-quals (clauses &optional initial)
  "Build a left-associated qualification without changing the order of tests."
  (dolist (clause clauses initial)
    (setf initial (and-qual initial clause))))

(defun local-expression-operand-shape (tag)
  "Identify the executable operand layout for an analyzed expression tag."
  (case tag
    ((:const :bool :scalar-array-const :col :tableoid :sort-output :window-ref :case-test) :leaf)
    ((:cast :not :is-null :is-bool :is-json :join-relabel :record-field :array :row-constructor :coalesce) '(1))
    ((:func :set-func :single-record :whole-row :unary) '(2))
    ((:and :or :concat :join-coalesce :nullif :simple-case :array-length :array-subscript :array-slice) '(1 2))
    ((:binop :indeterminate-comparison :row-order :any :all) '(2 3))
    ((:array-assign :array-slice-assign) '(1 2 3))
    (:outer-ref :outer-ref)
    (:subplan :subplan)
    (:in :in)
    (:case :case)
    (otherwise :structural)))

(defun some-analyzed-in-operand (predicate form)
  "Visit scalar and typed IN operands, skipping the surrounding option plist."
  (let ((options (cddddr form)))
    (or (funcall predicate (second form))
        (some predicate (third form))
        (let ((left (getf options :array-left)))
          (and left (funcall predicate left)))
        (some predicate (getf options :array-items))
        (some (lambda (pair) (some predicate pair)) (getf options :comparisons)))))

(defun some-analyzed-case-operand (predicate form)
  "Visit the WHEN conditions, THEN values, and ELSE value."
  (or (some (lambda (branch)
              (or (funcall predicate (first branch))
                  (funcall predicate (second branch))))
            (second form))
      (funcall predicate (third form))))

(defun some-local-plan-expression (predicate expression)
  "Visit local expression nodes until PREDICATE succeeds.
PREDICATE receives the node and may call the walker before returning.
Its second value can suppress descent without stopping the walk.
Subplans expose their test without entering the prepared query. Outer
references expose the operand evaluated in the outer frame."
  (labels ((walk (form)
             (when (consp form)
               (multiple-value-bind (found skip-children-p)
                   (funcall predicate form #'walk)
                 (or found
                     (unless skip-children-p
                       (let ((shape (local-expression-operand-shape (first form))))
                         (case shape
                           (:leaf nil)
                           (:in (some-analyzed-in-operand #'walk form))
                           (:case (some-analyzed-case-operand #'walk form))
                           (:subplan
                            (let ((subplan (second form)))
                              (and (sql-subplan-p subplan) (walk (sql-subplan-test subplan)))))
                           (:outer-ref (walk (third form)))
                           (:structural (or (walk (car form)) (walk (cdr form))))
                           (otherwise (some (lambda (position) (walk (nth position form))) shape))))))))))
    (declare (dynamic-extent #'walk))
    (not (null (walk expression)))))

(defun subquery-expression-p (expression)
  (and (consp expression) (eq (first expression) :subplan)))

(defun map-local-expression-operands (function form)
  "Copy FORM's local expression operands. Callers handle outer refs and subplans."
  (let ((shape (local-expression-operand-shape (first form))))
    (case shape
      (:leaf
       (if (and (eq (first form) :col) (getf (cddr form) :aggregate-layout-pending))
           form
           (copy-list form)))
      ((:outer-ref :subplan) (copy-list form))
      (:in (map-analyzed-in-operands function form))
      (:case
          (let ((copy (copy-list form)))
            (setf (second copy)
                  (mapcar (lambda (branch)
                            (list* (funcall function (first branch))
                                   (funcall function (second branch))
                                   (cddr branch)))
                          (second form))
                  (third copy) (funcall function (third form)))
            copy))
      (:structural (mapcar function form))
      (otherwise
       (let ((copy (copy-list form)))
         (dolist (position shape copy)
           (setf (nth position copy) (funcall function (nth position form)))))))))

(defun claim-query-rewrite (node seen)
  "Claim an owned mutable query node once for this rewrite."
  (unless (gethash node seen)
    (setf (gethash node seen) t)))

(defmacro do-insert-value-expressions ((place prepared) &body body)
  "Visit writable assignment locations before ON CONFLICT and RETURNING.
Multi-row subscript assignments first evaluate the input vectors in source
order. Walking the actual cells avoids building a second target list and
keeps rewrites visible to execution."
  (let ((query (gensym)) (row (gensym)) (cell (gensym)))
    `(let ((,query ,prepared))
       (when (eq (getf ,query :dml-type) :insert)
         (dolist (,row (getf ,query :indirect-input-rows))
           (loop for ,cell across ,row
                 do (symbol-macrolet ((,place (cdr ,cell))) ,@body)))
         (dolist (,row (getf ,query :rows))
           (loop for ,cell on ,row
                 do (symbol-macrolet ((,place (car ,cell))) ,@body)))))))

(defun map-prepared-query-expressions
    (function prepared &optional (depth 0) (seen (make-hash-table :test #'eq)) before-children
                         include-window-validation-keys-p)
  "Rewrite executable expressions with nesting depth, excluding saved raw ASTs.
A non-NIL result from BEFORE-CHILDREN replaces the node and stops descent.
INCLUDE-WINDOW-VALIDATION-KEYS-P also visits analysis-only window keys."
  (labels
      ((expression (form level)
         (cond
           ((atom form) form)
           ((and before-children (funcall before-children form level)))
           ((eq (first form) :outer-ref) (funcall function form level))
           ((subquery-expression-p form)
            (let ((descriptor (second form)))
              (when (claim-query-rewrite descriptor seen)
                (setf (sql-subplan-test descriptor)
                      (expression (sql-subplan-test descriptor) level))
                (query (sql-subplan-prepared descriptor) (1+ level))))
            (funcall function form level))
           (t (funcall function
                       (map-local-expression-operands
                        (lambda (part) (expression part level)) form) level))))
       (query (state level)
         (unless (and state (claim-query-rewrite state seen))
           (return-from query nil))
         (dolist (definition (getf state :ctes))
           (query (sql-cte-prepared definition) (1+ level)))
         (if (getf state :set-operation)
             (progn
               (query (getf state :left) level)
               (query (getf state :right) level))
             (progn
               (setf (getf state :where) (expression (getf state :where) level)
                     (getf state :having) (expression (getf state :having) level)
                     (getf state :group-keys)
                     (mapcar (lambda (form) (expression form level)) (getf state :group-keys))
                     (getf state :set-functions)
                     (mapcar (lambda (form) (expression form level)) (getf state :set-functions)))
               (do-insert-value-expressions (value state)
                 (setf value (expression value level)))
               (dolist (target (getf state :targets))
                 (setf (getf target :expr) (expression (getf target :expr) level)))
               (dolist (join (getf state :joins))
                 (setf (getf join :qual) (expression (getf join :qual) level)))
               (setf (getf state :window-keys)
                     (mapcar (lambda (form) (expression form level)) (getf state :window-keys)))
               (when (and include-window-validation-keys-p (getf state :window-validation-keys))
                 (setf (getf state :window-validation-keys)
                       (mapcar (lambda (form) (expression form level))
                               (getf state :window-validation-keys))))
               (dolist (window (getf state :windows))
                 (map-window-expressions (lambda (form) (expression form level)) window))
               (dolist (aggregate (getf state :aggregates))
                 (when (getf aggregate :direct-args)
                   (setf (getf aggregate :direct-args)
                         (mapcar (lambda (form) (expression form level)) (getf aggregate :direct-args))))
                 (setf (getf aggregate :input) (expression (getf aggregate :input) level))
                 (when (getf aggregate :aggregate-filter)
                   (setf (getf aggregate :aggregate-filter)
                         (expression (getf aggregate :aggregate-filter) level)))
                 (let ((sort (getf aggregate :aggregate-sort)))
                   (when sort
                     (setf (getf sort :order-inputs)
                           (mapcar (lambda (form) (expression form level)) (getf sort :order-inputs))))))
               (dolist (relation (getf state :source-relations (getf state :relations)))
                 (when (getf relation :subquery-prepared)
                   (query (getf relation :subquery-prepared) (1+ level))))))
         (dolist (key '(:limit :offset))
           (let ((count (getf state key)))
             (when (consp count)
               (setf (getf state key) (expression count level)))))
         (setf (getf state :order)
               (mapcar (lambda (item) (cons (expression (car item) level) (cdr item)))
                       (getf state :order)))))
    (query prepared depth))
  prepared)

(defun visit-prepared-query-local-expressions (function prepared &optional include-window-declarations-p)
  "Visit expression roots in PREPARED without rewriting any query storage."
  (unless (getf prepared :set-operation)
    (funcall function (getf prepared :where))
    (when (eq (getf prepared :dml-type) :merge)
      (funcall function (getf prepared :on))
      (dolist (arm (getf prepared :arms))
        (funcall function (getf arm :condition))
        (dolist (assignment (getf arm :sets))
          (funcall function (cdr assignment)))
        (dolist (value (getf arm :values))
          (when (consp value) (funcall function value)))))
    (funcall function (getf prepared :having))
    (dolist (key '(:group-keys :set-functions))
      (mapc function (getf prepared key)))
    (do-insert-value-expressions (value prepared) (funcall function value))
    (dolist (target (getf prepared :targets)) (funcall function (getf target :expr)))
    (dolist (join (getf prepared :joins)) (funcall function (getf join :qual)))
    (mapc function (getf prepared :window-keys))
    (dolist (window (if include-window-declarations-p
                        (append (getf prepared :windows) (getf prepared :named-windows))
                        (getf prepared :windows)))
      (funcall function (getf window :input))
      (when (getf window :aggregate-filter)
        (funcall function (getf window :aggregate-filter)))
      (mapc function (getf window :partition))
      (dolist (item (getf window :order)) (funcall function (car item)))
      (let ((frame (getf window :frame)))
        (when (eq (first frame) :range-offset)
          (dolist (bound (rest frame))
            (when (consp bound) (funcall function (second bound)))))))
    (dolist (aggregate (getf prepared :aggregates))
      (funcall function (getf aggregate :input))
      (mapc function (getf aggregate :direct-args))
      (when (getf aggregate :aggregate-filter)
        (funcall function (getf aggregate :aggregate-filter)))
      (mapc function (getf (getf aggregate :aggregate-sort) :order-inputs))))
  (dolist (item (getf prepared :order)) (funcall function (car item)))
  (dolist (key '(:limit :offset))
    (let ((count (getf prepared key)))
      (when (consp count) (funcall function count))))
  (values))

(defun visit-prepared-query-expressions (function prepared &optional (depth 0) query-function descend-p expression-leaf-p
                                                             include-window-declarations-p)
  "Visit executable nodes and query scopes, pruning scopes rejected by DESCEND-P.
EXPRESSION-LEAF-P can stop descent beneath a node, including a subplan.
INCLUDE-WINDOW-DECLARATIONS-P also visits expressions in unused named windows."
  (labels ((expression (form level)
             (some-local-plan-expression
              (lambda (node walk)
                (case (first node)
                  (:outer-ref
                   (funcall function node level)
                   (values nil t))
                  (:subplan
                   (unless (and expression-leaf-p (funcall expression-leaf-p node))
                     (let ((descriptor (second node)))
                       (funcall walk (sql-subplan-test descriptor))
                       (query (sql-subplan-prepared descriptor) (1+ level))))
                   (funcall function node level)
                   (values nil t))
                  (otherwise
                   (funcall function node level)
                   (values nil (and expression-leaf-p (funcall expression-leaf-p node))))))
              form))
           (query (state level)
             (when (and descend-p (not (funcall descend-p state)))
               (return-from query nil))
             (when query-function (funcall query-function state level))
             (dolist (definition (getf state :ctes))
               (query (sql-cte-prepared definition) (1+ level)))
             (when (getf state :set-operation)
               (query (getf state :left) level)
               (query (getf state :right) level))
             (visit-prepared-query-local-expressions
              (lambda (form) (expression form level)) state include-window-declarations-p)
             (unless (getf state :set-operation)
               (dolist (relation (getf state :source-relations (getf state :relations)))
                 (when (getf relation :subquery-prepared)
                   (query (getf relation :subquery-prepared) (1+ level)))))))
    (query prepared depth))
  (values))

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

(defun prepared-query-outer-depths (prepared)
  ;; Follow referenced producers only: these depths select runtime frame and
  ;; cache ownership, unlike the broader walk used for lateral legality.
  (let ((depths nil) (seen (make-hash-table :test #'eq)))
    (labels
        ((expression (form level)
           (some-local-plan-expression
            (lambda (node walk)
              (case (first node)
                (:outer-ref
                 (when (> (second node) level)
                   (pushnew (- (second node) level) depths))
                 (values nil t))
                (:subplan
                 (let ((subplan (second node)))
                   (funcall walk (sql-subplan-test subplan))
                   (query (sql-subplan-prepared subplan) (1+ level)))
                 (values nil t))))
            form))
         (query (state level)
           (unless (member level (gethash state seen))
             (push level (gethash state seen))
             (visit-prepared-query-local-expressions
              (lambda (form) (expression form level)) state)
             (if (getf state :set-operation)
                 (progn (query (getf state :left) level) (query (getf state :right) level))
                 (progn
                   (dolist (relation (getf state :source-relations (getf state :relations)))
                     (cond ((getf relation :cte-worktable) nil)
                           ((getf relation :cte)
                            (query (sql-cte-prepared (getf relation :cte))
                                   (+ level 1 (- (getf relation :cte-levelsup)))))
                           ((getf relation :subquery-prepared)
                            (query (getf relation :subquery-prepared) (1+ level))))))))))
      (query prepared 0))
    (sort depths #'<)))

(defun lift-group-key (expression depth)
  "Express a grouping key in a descendant scope for whole-expression matching.
Keys owning subplans need query-level rebasing and are left to the existing
local and outer-reference rewrites."
  (labels ((lift (form)
             (cond
               ((atom form) form)
               ((member (first form) '(:col :whole-row :tableoid))
                (list :outer-ref depth form :type (expr-type form) :typmod (expr-typmod form)))
               ((eq (first form) :outer-ref)
                (let ((copy (copy-list form)))
                  (incf (second copy) depth)
                  copy))
               ((eq (first form) :subplan) (return-from lift-group-key nil))
               (t (map-local-expression-operands #'lift form)))))
    (lift expression)))

(defun make-subplan-group-key-matcher (group-keys)
  "Match complex grouping keys before rejecting the outer references inside them."
  (let ((complex
          (loop for key in group-keys for slot from 1
                unless (eq (first key) :col) collect (cons slot key)))
        (lifted-by-depth nil))
    (labels ((keys-at-depth (depth)
               (let ((entry (assoc depth lifted-by-depth)))
                 (unless entry
                   (setf entry
                         (cons depth
                               (loop for (slot . key) in complex
                                     for lifted = (lift-group-key key depth)
                                     collect (list slot (first key) lifted
                                                   (unless lifted
                                                     (subquery-group-comparison-key key depth))))))
                   (push entry lifted-by-depth))
                 (cdr entry))))
      (when complex
        (lambda (expression depth)
          (let ((signature nil))
            (loop for (slot tag lifted key) in (keys-at-depth depth)
                  when (if lifted
                           (same-group-key-p expression lifted)
                           (and (eq tag (first expression))
                                (equal key (or signature
                                               (setf signature (subquery-group-comparison-key expression 0))))))
                    return (list :outer-ref depth (aggregate-output-ref slot (expr-type expression))
                                 :type (expr-type expression) :typmod (expr-typmod expression)))))))))

(defun rewrite-subplan-group-columns (form group-keys scope)
  (let ((descriptor (second form)))
    (when (member scope (sql-subplan-grouped-contexts descriptor) :test #'eq)
      (return-from rewrite-subplan-group-columns form))
    (push scope (sql-subplan-grouped-contexts descriptor))
    (setf (sql-subplan-test descriptor)
          (rewrite-aggregate-columns (sql-subplan-test descriptor) group-keys scope))
    (map-prepared-query-expressions
     (lambda (expression level)
       (if (and (eq (first expression) :outer-ref) (= (second expression) level))
           ;; Raw and coerced IN operands can share the same outer reference.
           (let ((copy (copy-list expression)))
             (setf (third copy)
                   (rewrite-aggregate-columns (third expression) group-keys scope))
             copy)
           expression))
     (sql-subplan-prepared descriptor) 1 (make-hash-table :test #'eq)
     (make-subplan-group-key-matcher group-keys) t))
  form)

(defun finalize-query-group-expressions (targets order group-keys scope projected-order-p window-key-targets)
  (let ((rewritten (make-hash-table :test #'eq)))
    (flet ((rewrite (expression)
             (multiple-value-bind (value found) (gethash expression rewritten)
               (if found value
                   (setf (gethash expression rewritten)
                         (rewrite-aggregate-columns expression group-keys scope))))))
      (dolist (target targets)
        (setf (getf target :expr) (rewrite (getf target :expr))))
      (let ((order (if projected-order-p order
                       (mapcar (lambda (item) (cons (rewrite (car item)) (cdr item))) order))))
        ;; PostgreSQL checks window keys as junk targets even for unused declarations.
        (dolist (target window-key-targets)
          (rewrite (getf target :expr)))
        order))))

(defun aggregate-input-owner-depth (input)
  "Return the input's owning query depth and the nearest aggregate, variable and CTE depths."
  (let ((minimum nil)
        (aggregate-minimum nil)
        (variable-minimum nil)
        (cte-minimum nil)
        (cte-name nil))
    (labels ((note (depth expression)
               (setf minimum (if minimum (min minimum depth) depth))
               (if (and (eq (first expression) :col)
                        (getf (cddr expression) :aggregate-output))
                   (setf aggregate-minimum
                         (if aggregate-minimum (min aggregate-minimum depth) depth))
                   (setf variable-minimum
                         (if variable-minimum (min variable-minimum depth) depth))))
             (note-cte (prepared level)
               (dolist (relation (getf prepared :source-relations (getf prepared :relations)))
                 (let ((cte (or (getf relation :cte) (getf relation :cte-worktable)))
                       (levelsup (getf relation :cte-levelsup)))
                   (when (and cte levelsup (>= levelsup level))
                     (let ((depth (- levelsup level)))
                       (when (or (null cte-minimum) (< depth cte-minimum))
                         (setf cte-minimum depth
                               cte-name (or (getf relation :alias) (sql-cte-name cte)))))))))
             (note-outer (form level)
               (when (and (eq (first form) :outer-ref) (>= (second form) level))
                 (note (- (second form) level) (third form)))))
      (some-local-plan-expression
       (lambda (form walk)
         (case (first form)
           (:outer-ref
            (note-outer form 0)
            (values nil t))
           ((:col :whole-row :tableoid)
            (note 0 form)
            (values nil t))
           (:subplan
            (let ((descriptor (second form)))
              (funcall walk (sql-subplan-test descriptor))
              (visit-prepared-query-expressions #'note-outer
                                                (sql-subplan-prepared descriptor) 1 #'note-cte))
            (values nil t))))
       input))
    (values (or minimum 0) aggregate-minimum variable-minimum cte-minimum cte-name)))

(defun rebase-aggregate-input (input owner-depth)
  (let ((seen nil))
    (labels ((rebase (form level)
               (cond
                 ((atom form) form)
                 ((eq (first form) :outer-ref)
                  (let ((depth (- (second form) owner-depth)))
                    (cond ((and (zerop level) (zerop depth)) (third form))
                          ((>= (second form) (+ level owner-depth))
                           (list :outer-ref depth (third form)
                                 :type (expr-type form) :typmod (expr-typmod form)))
                          (t form))))
                 ((subquery-expression-p form)
                  (let ((descriptor (second form)))
                    (unless seen (setf seen (make-hash-table :test #'eq)))
                    (when (claim-query-rewrite descriptor seen)
                      (setf (sql-subplan-test descriptor)
                            (rebase (sql-subplan-test descriptor) level))
                      (map-prepared-query-expressions
                       (lambda (part nesting)
                         (if (eq (first part) :outer-ref) (rebase part nesting) part))
                       (sql-subplan-prepared descriptor) (1+ level) seen)))
                  form)
                 (t (map-local-expression-operands (lambda (part) (rebase part level)) form)))))
      (rebase input 0))))

(defvar *group-key-depth-shift* nil
  "When bound to a depth, compare grouping expressions using scope-relative keys.")

(defvar *semantic-key-query-depth* 0)

(defun semantic-key-child-query (prepared &optional (levels 1))
  (if *group-key-depth-shift*
      (let ((*semantic-key-query-depth* (+ *semantic-key-query-depth* levels)))
        (prepared-query-semantic-key prepared))
      (prepared-query-semantic-key prepared)))

(defun subquery-group-comparison-key (expression shift)
  "Build a comparison key without copying or changing executable query trees."
  (let ((*group-key-depth-shift* shift)
        (*semantic-key-query-depth* 0))
    (subquery-semantic-key expression)))

(defun subquery-semantic-key (form)
  "Compare analyzed query meaning without scopes, plans or descriptor identity."
  (cond ((sql-jsonb-p form) (list :jsonb (sql-jsonb-output form)))
        ((sql-decimal-p form) (list :numeric (sql-numeric-coefficient form) (sql-numeric-scale form)))
        ((sql-expression-key-p form)
         (list :expression-key (sql-expression-key-value form)))
        ((sql-subplan-p form)
         (list :subplan (sql-subplan-kind form)
               (semantic-key-child-query (sql-subplan-prepared form))
               (subquery-semantic-key (sql-subplan-test form))))
        ((sql-record-p form)
         (list :record (subquery-semantic-key (sql-record-fields form))
               (subquery-semantic-key (sql-record-values form))))
        ((and *group-key-depth-shift* (consp form) (eq (first form) :outer-ref))
         (let ((depth (second form))
               (shift *group-key-depth-shift*)
               (*group-key-depth-shift* 0))
           (list :outer-ref (if (>= depth *semantic-key-query-depth*) (+ depth shift) depth)
                 (subquery-semantic-key (third form))
                 :type (expr-type form) :typmod (expr-typmod form))))
        ((and *group-key-depth-shift* (plusp *group-key-depth-shift*)
              (zerop *semantic-key-query-depth*) (consp form)
              (member (first form) '(:col :whole-row :tableoid)))
         (let ((depth *group-key-depth-shift*)
               (*group-key-depth-shift* 0))
           (list :outer-ref depth (subquery-semantic-key form)
                 :type (expr-type form) :typmod (expr-typmod form))))
        ((and *group-key-depth-shift* (consp form) (member (first form) '(:col :window-ref)))
         ;; The prepared descriptors carry meaning. Cached expression keys
         ;; still describe the original scope.
         (let ((options (copy-list (cddr form))))
           (remf options :aggregate-key)
           (remf options :window-key)
           (list* (first form) (second form) (subquery-semantic-key options))))
        ((and (consp form) (eq (first form) :col)
              (getf (cddr form) :aggregate-key))
         (sql-expression-key-value (getf (cddr form) :aggregate-key)))
        ((and (consp form) (eq (first form) :tableoid))
         (list :tableoid (getf (cddr form) :source-index) (getf (cddr form) :table-oid)))
        ((and (consp form) (eq (first form) :whole-row))
         (list :whole-row (getf (cdddr form) :source-index)
               (subquery-semantic-key (third form))
               :type (expr-type form) :typmod (expr-typmod form)
               :fields (subquery-semantic-key (getf (cdddr form) :fields))))
        ((consp form) (cons (subquery-semantic-key (car form))
                            (subquery-semantic-key (cdr form))))
        ((and (vectorp form) (not (stringp form)))
         (list :vector (map 'list #'subquery-semantic-key form)))
        (t form)))

(defun cte-definition-semantic-key (definition &optional (levels 1))
  (list (sql-cte-name definition) (sql-cte-aliases definition)
        (sql-cte-materialized definition)
        (semantic-key-child-query (sql-cte-prepared definition) levels)))

(defun reference-cte-semantic-key (definition levelsup)
  "Serialize a CTE definition at its declaration level."
  (if (and *group-key-depth-shift* (>= levelsup *semantic-key-query-depth*))
      ;; A referenced outer definition is outside the expression being lifted.
      (let ((*group-key-depth-shift* nil))
        (cte-definition-semantic-key definition))
      (cte-definition-semantic-key definition (- 1 levelsup))))

(defun prepared-query-semantic-key (prepared)
  ;; Capture analyzed query meaning without transient scope or plan identity.
  (list
   :query
   :ctes (mapcar #'cte-definition-semantic-key (getf prepared :ctes))
   :set-operation (getf prepared :set-operation)
   :arms (when (getf prepared :set-operation)
           (list (prepared-query-semantic-key (getf prepared :left))
                 (prepared-query-semantic-key (getf prepared :right))))
   :coercions (subquery-semantic-key (getf prepared :coercions))
   :targets (mapcar (lambda (target)
                      (list (getf target :name) (getf target :type) (getf target :typmod)
                            (subquery-semantic-key (getf target :expr))))
                    (getf prepared :targets))
   :relations
   (mapcar (lambda (relation)
             (let ((levelsup (getf relation :cte-levelsup)))
               (list (pg-class-oid (getf relation :table))
                     (getf relation :alias) (getf relation :offset) (getf relation :width)
                     (cond ((getf relation :cte-worktable)
                            (list :worktable (sql-cte-name (getf relation :cte))))
                           ((getf relation :cte)
                            (reference-cte-semantic-key (getf relation :cte) (or levelsup 0))))
                     (if (and *group-key-depth-shift* levelsup
                              (>= levelsup *semantic-key-query-depth*))
                         (+ levelsup *group-key-depth-shift*)
                         levelsup)
                     (when (getf relation :subquery-prepared)
                       (semantic-key-child-query (getf relation :subquery-prepared))))))
           (getf prepared :source-relations))
   :where (subquery-semantic-key (getf prepared :where))
   :having (subquery-semantic-key (getf prepared :having))
   :has-having (getf prepared :has-having)
   :joins (subquery-semantic-key (getf prepared :joins))
   :group-keys (subquery-semantic-key (getf prepared :group-keys))
   :aggregates (mapcar (lambda (aggregate)
                         (list (getf aggregate :kind) (getf aggregate :type)
                               (subquery-semantic-key (getf aggregate :input))
                               (subquery-semantic-key (getf aggregate :aggregate-sort))
                               (subquery-semantic-key (getf aggregate :aggregate-filter))
                               (subquery-semantic-key (getf aggregate :direct-args))))
                       (getf prepared :aggregates))
   :order (subquery-semantic-key (getf prepared :order))
   :limit (subquery-semantic-key (getf prepared :limit))
   :with-ties-p (getf prepared :with-ties-p)
   :offset (subquery-semantic-key (getf prepared :offset))
   :windows (subquery-semantic-key (getf prepared :windows))
   :window-keys (subquery-semantic-key (getf prepared :window-keys))
   :distinct (if (getf prepared :distinct-on-indices)
                 (list :on (getf prepared :distinct-on-indices) (getf prepared :explicit-order-count))
                 (getf prepared :distinct))
   :set-functions (subquery-semantic-key (getf prepared :set-functions))))

(defun analyze-sublink (expression scope)
  ;; Analyze against the enclosing scope before enforcing the output type boundary.
  (unless *select-sublinks-allowed-p*
    (ereport "0A000" "~a"
             (if *analyzing-call-arguments-p*
                 "cannot use subquery in CALL argument"
                 "subqueries are not allowed in this expression")))
  (let* ((kind (second expression))
         (prepared (prepare-select-internal (third expression) scope))
         (targets (getf prepared :targets))
         (target (first targets))
         (type (getf target :type))
         (typmod (getf target :typmod))
         (descriptor (make-sql-subplan :kind kind :prepared prepared)))
    (unless (or (eq kind :exists) (= (length targets) 1))
      (ereport "42601" "subquery must return only one column"))
    (when (member kind '(:any :all))
      (let* ((operator (fifth expression))
             (output (annotate-expression-collation
                      (list :subquery-output :type type :typmod typmod)
                      (expr-collation (set-operation-collation-input target)) nil))
             (raw-left (fourth expression))
             (pattern-p (pattern-comparison-operator-p operator))
             (left (or (analyze-common-type-input raw-left scope t)
                       (let ((type (if pattern-p
                                       (pattern-operand-type operator output)
                                       (comparison-parameter-type output))))
                         (unless type
                           (report-operator-resolution-error
                            operator (list (list :const +null+ :type :text) output)))
                         (resolve-deferred-query-parameter raw-left type scope))))
             (operands (if pattern-p
                           (coerce-pattern-operands operator left output)
                           (analyze-comparison-operands left output operator t)))
             (comparison (make-collation-aware-comparison operator operands left output)))
        (when (analyzed-expression-contains-set-p comparison)
          (ereport "42804" "row comparison operator must not return a set"))
        (setf (sql-subplan-test descriptor) comparison)))
    (when (eq kind :array)
      (setf type (or (sql-array-type type)
                     (ereport "0A000" "ARRAY subquery element type ~a is not supported" type))
            typmod -1))
    (when (member kind '(:exists :any :all))
      (setf type :bool typmod -1))
    (push descriptor *select-sublinks*)
    (let ((result (list :subplan descriptor :type type :typmod typmod
                        :result-name (case kind (:exists "exists") (:array "array")
                                           (:scalar (getf target :name)) (t "?column?"))))
          (output (getf target :expr)))
      (when (eq kind :scalar)
        (let ((oid (expression-named-row-type-oid output)))
          (when oid (setf (getf (cddr result) :row-type-oid) oid))))
      (when (and output (member kind '(:scalar :array)))
        (let ((oid (or (getf target :collation-oid) (expr-collation output))))
          (unless (= oid (sql-type-collation-oid type))
            (nconc result (list :collation-oid oid :explicit-collation-p nil)))))
      result)))
