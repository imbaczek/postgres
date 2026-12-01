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
      ((:not :is-null :is-bool :cast :join-relabel :unary :binop :any :all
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
                            (getf child :distinct) (getf child :limit)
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

(defun plan-prepared-select (prepared)
  "Build child plans without the catalog lock, then flatten their registration."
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
    (return-from plan-prepared-select (plan-prepared-union prepared)))
  (plan-expression-subqueries prepared)
  (plan-cte-reference-filters prepared)
  (push-view-reference-filters prepared)
  (dolist (relation (getf prepared :relations))
    (when (getf relation :subquery-prepared)
      (setf (getf relation :subquery-plan)
            (plan-prepared-select (getf relation :subquery-prepared)))))
  (multiple-value-bind (selected-paths alternatives) (select-plan-path-candidates prepared)
    (setf (getf prepared :relations)
          (loop for relation in (getf prepared :relations)
                for path in selected-paths for relation-index from 0
                collect (let ((copy (copy-list relation)))
                          (setf (getf copy :path) path
                                (getf copy :environment-width)
                                (select-scope-width (getf prepared :scope)))
                          (when (and (getf prepared :join-order)
                                     (= relation-index (first (getf prepared :join-order))))
                            (setf (getf copy :join-order-base) t))
                          copy)))
    (let* ((registered (flatten-select-subplans prepared))
           (logical (build-select-plan-tree prepared nil selected-paths))
           (physical (build-select-plan-tree prepared t selected-paths))
           (alternative-plans (mapcar (lambda (paths) (build-select-plan-tree prepared t paths))
                                      alternatives)))
      (finish-query-plan prepared registered logical physical alternative-plans))))

(defun sql-group-value-payload (value)
  ;; Equal values must have equal grouping keys, including values nested in
  ;; records or arrays. In particular, numeric display scale is not significant.
  ;; Check record field support before building the key, even for NULL fields.
  (cond
    ((sql-jsonb-p value) (list :jsonb (sql-jsonb-equality-key value)))
    ((sql-decimal-p value) (sql-numeric-rational value))
    ((floatp value) (sql-float-group-key value))
    ((sql-uuid-p value) (list :uuid (coerce (sql-uuid-bytes value) 'list)))
    ((sql-interval-p value) (sql-interval-comparison-value value))
    ((sql-timetz-p value) (multiple-value-list (sql-timetz-comparison-values value)))
    ((sql-array-p value)
     (list :array (sql-array-element-type-id value)
           (sql-array-dimensions value) (sql-array-lower-bounds value)
           (map 'list #'sql-group-value-payload (sql-array-elements value))))
    ((sql-record-p value)
     (list :record (mapcar #'second (sql-record-fields value))
           (loop for field in (sql-record-fields value)
                 for datum across (sql-record-values value)
                 do (check-record-field-comparison (second field) nil)
                 collect (sql-group-value-payload datum))))
    ((consp value) (cons (sql-group-value-payload (car value))
                         (sql-group-value-payload (cdr value))))
    ((and (vectorp value) (not (stringp value)))
     (map 'list #'sql-group-value-payload value))
    (t value)))

(defun sql-group-value-key (value type)
  "Build a SQL-value key; SQL NULLs compare equal for grouping."
  (if (eq value +null+)
      (list :null type)
      (list :value type
            (sql-group-value-payload value))))

(defun physical-scan-relation (node registered-relations)
  "Resolve the registered table and validate the scan node's relation identity."
  (let* ((relation-index (second node))
         (relation (and (integerp relation-index)
                        (<= 0 relation-index)
                        (< relation-index (length registered-relations))
                        (nth relation-index registered-relations)))
         (table (and relation (getf relation :table))))
    (unless (and table
                 (integerp (third node))
                 (= (third node) (pg-class-oid table)))
      (error "Physical scan relation does not match its registered table"))
    relation))

(defun physical-index-scan-parameter (node)
  (seventh node))

(defun physical-scan-path (node relation)
  "Resolve a registered scan handle and verify it matches the physical node."
  (let ((table (getf relation :table)))
    (unless (and table
                 (integerp (third node))
                 (= (third node) (pg-class-oid table)))
      (error "Physical scan relation does not match its registered table")))
  (case (first node)
    (:seq-scan (make-select-scan-path :kind :seq-scan))
    (:index-scan
     (let* ((path (getf relation :path))
            (index (and (eq (select-scan-path-kind path) :index-scan)
                        (select-scan-path-index path))))
       (unless (and index
                    (= (pg-index-oid index) (fourth node))
                    (= (pg-index-table-oid index) (third node)))
         (error "Physical IndexScan has no matching registered index"))
       (make-select-scan-path :kind :index-scan
                              :index index
                              :qual (fifth node)
                              :key (sixth node)
                              :range (select-scan-path-range path)
                              :parameter-expr (physical-index-scan-parameter node)
                              :selectivity
                              (select-scan-path-selectivity path))))))

(defun query-plan-index-relfilenodes (plan registered-relations)
  "Validate scan handles and return sorted, unique index lease relfilenodes.
Include selected scan indexes and registered TOAST indexes, signalling an error
if a registered TOAST index is missing."
  (dolist (node (collect-query-plan-nodes (query-plan-physical plan)))
    (when (eq (first node) :index-scan)
      (physical-scan-path node (physical-scan-relation node registered-relations))))
  (dolist (relation registered-relations)
    (let ((toast-nodes (getf relation :registered-toast-nodes)))
      (when (and toast-nodes (< (buf-nblocks (second toast-nodes)) 2))
        (ereport "XX001" "TOAST index is missing"))))
  (sort
   (remove-duplicates
    (loop for relation in registered-relations
          for path = (getf relation :path)
          for toast-nodes = (getf relation :registered-toast-nodes)
          append (append (when toast-nodes (list (second toast-nodes)))
                         (when (and path (eq (select-scan-path-kind path) :index-scan))
                           (list (pg-index-relfilenode (select-scan-path-index path))))))
    :test #'eql)
   #'<))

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
