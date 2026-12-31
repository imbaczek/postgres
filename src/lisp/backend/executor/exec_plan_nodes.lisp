;;;; Physical plan nodes, instrumentation slots and relation handle traversal.

(in-package #:pg)

(defstruct hash-join-stats
  "Cumulative work across node loops and the largest charged build block."
  (candidates 0)
  (spill-batches 0)
  (build-blocks 0)
  (peak-build-bytes 0)
  key-probes)

(defstruct plan-node-metadata
  estimated-rows
  estimated-cost
  estimated-startup-cost
  (actual-row-count 0)
  (filtered-row-count 0)
  resources
  sort-methods
  hash-join-stats
  bitmap-stats
  index-only-stats
  (actual-loops 0)
  (actual-startup-time-ticks 0)
  (actual-total-time-ticks 0)
  selection-rule)

(defun plan-node-metadata-actual-rows (metadata)
  "Compute the row average from all loops, including loops with no output."
  (let ((loops (plan-node-metadata-actual-loops metadata)))
    (when (plusp loops)
      (/ (plan-node-metadata-actual-row-count metadata) loops))))

(defstruct (query-plan (:constructor %make-query-plan))
  logical
  physical
  alternatives
  prepared
  (metadata (make-hash-table :test #'eq)))

(defvar *query-plan-instrumentation-p* nil
  "NIL disables node statistics, :ROWS collects counts, and T also collects timing.")

(defvar *explain-estimates-p* nil
  "Capture planner estimates for EXPLAIN with costs enabled.")

(defun query-plan-sexp (plan)
  "Return the inspectable logical/physical plan artifact."
  (list :logical (query-plan-logical plan)
        :physical (query-plan-physical plan)
        :alternatives (query-plan-alternatives plan)))

(defun implied-equality-rows (rows)
  "Use PostgreSQL's default equality selectivity for a same-input expression."
  (max 1 (round (* rows 0.005d0))))

(defun implied-equality-filter-p (node)
  (and (eq (first node) :filter) (eq (fourth node) :implied-equality)))

(defun query-plan-node-shape (node)
  "Return NODE's child layout and whether slot two is a relation handle."
  (when (consp node)
    (case (first node)
      ((:scan :seq-scan :index-scan :index-only-scan :cte-scan :worktable-scan)
       (values :leaf t))
      ((:subquery-scan :bitmap-heap-scan) (values :fourth t))
      (:bitmap-index-scan :leaf)
      ((:bitmap-and :bitmap-or) :bitmap-inputs)
      (:result :leaf)
      ((:with-ctes :window-input :window :filter :project :sort :limit
         :distinct :hash-distinct :sorted-distinct :distinct-on :hash-distinct-on :project-set :set-op)
       :third)
      ((:top-n :aggregate :hash-aggregate :sorted-aggregate) :fourth)
      ((:join :nested-loop-join :hash-join :merge-join :recursive-union) :pair)
      (:append :append))))

(defun query-plan-relation-node-p (node)
  "Whether NODE carries a relation handle in slot two."
  (nth-value 1 (query-plan-node-shape node)))

(defun map-query-plan-children (function node &optional (shape (query-plan-node-shape node)))
  "Visit immediate plan children in execution tree order.
CTE definitions and expression subplans belong to their own plan domains."
  (flet ((visit (child)
           (when child (funcall function child))))
    (case shape
      (:third (visit (third node)))
      (:fourth (visit (fourth node)))
      (:pair (visit (third node)) (visit (fourth node)))
      (:bitmap-inputs (dolist (child (rest node)) (visit child)))
      (:append (dolist (arm (second node)) (visit (second arm)))))))

(defun map-query-plan-nodes (function tree)
  "Visit local plan nodes in preorder, leaving metadata opaque."
  (declare (dynamic-extent function))
  (labels ((visit (node)
             (let ((shape (query-plan-node-shape node)))
               (when shape
                 (funcall function node)
                 (map-query-plan-children #'visit node shape)))))
    (declare (dynamic-extent #'visit))
    (visit tree)))

(defun collect-query-plan-nodes (tree)
  "Collect the local plan nodes in preorder, leaving metadata opaque."
  (let ((nodes nil))
    (map-query-plan-nodes (lambda (node) (push node nodes)) tree)
    (nreverse nodes)))

(defvar *active-query-plan* nil)

(defun inner-joins-only-p (joins)
  (every (lambda (join) (member (getf join :type) '(:inner :cross))) joins))

(defun query-plan-cte-definitions (plan)
  (let ((result nil))
    (dolist (node (collect-query-plan-nodes (query-plan-physical plan)) (nreverse result))
      (when (eq (first node) :with-ctes)
        (dolist (definition (second node))
          (when (sql-cte-plan definition) (pushnew definition result :test #'eq)))))))

(defun query-plan-cte-reference-plans (plan)
  (remove-duplicates
   (loop for relation in (getf (query-plan-prepared plan) :relations)
         when (getf relation :cte-reference-plan) collect (getf relation :cte-reference-plan))
   :test #'eq))

(defun expression-subquery-relations (prepared)
  (mapcan (lambda (descriptor)
            (copy-list (getf (query-plan-prepared (sql-subplan-plan descriptor)) :relations)))
          (getf prepared :sublinks)))

(defun query-plan-expression-subplans (plan)
  "Collect descriptors in physical execution expressions in discovery order."
  (let ((descriptors nil))
    (some-local-plan-expression
     (lambda (form walk)
       (declare (ignore walk))
       (when (subquery-expression-p form)
         (let ((descriptor (second form)))
           (if (and (sql-subplan-p descriptor)
                    (not (member descriptor descriptors :test #'eq)))
               (progn (push descriptor descriptors) nil)
               (values nil t)))))
     (query-plan-physical plan))
    (nreverse descriptors)))

(defun rebase-select-plan-tree (tree offset)
  "Copy nested SELECT IR, rebasing relation handles but keeping local Var slots."
  (let ((copy (copy-tree tree)))
    (map-query-plan-nodes
     (lambda (node)
       (when (query-plan-relation-node-p node)
         (incf (second node) offset)))
     copy)
    copy))

(defun physical-plan-node-children (node)
  (let ((children nil))
    (map-query-plan-children (lambda (child) (push child children)) node)
    (nreverse children)))
