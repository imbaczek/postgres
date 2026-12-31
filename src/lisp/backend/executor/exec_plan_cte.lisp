;;;; Choose CTE materialization and plan safe, per-reference filters.

(in-package #:pg)

(defvar *cte-pull-planning-p* nil)

(defvar *cte-retain-window-junk-p* nil "Retain unused named-window outputs in shared CTE producer plans.")

(defun cte-volatile-call-p (form)
  (and (member (first form) '(:func :set-func :single-record))
       (analyzed-function-volatile-p form)))

(defun cte-expression-volatile-p (form &key skip-outer-references)
  "Check executable operands and explicitly visit nested subquery scopes."
  (some-local-plan-expression
   (lambda (node walk)
     (cond ((and skip-outer-references (eq (first node) :outer-ref))
            (values nil t))
           ((subquery-expression-p node)
            (let ((subplan (second node)))
              (values (or (funcall walk (sql-subplan-test subplan))
                          (cte-query-volatile-p (sql-subplan-prepared subplan)))
                      t)))
           (t (cte-volatile-call-p node))))
   form))

(defun cte-query-volatile-p (prepared)
  "Find volatile work without changing the expressions owned by PREPARED."
  (labels ((inspect-expression (form)
             (when (cte-expression-volatile-p form :skip-outer-references t)
               (return-from cte-query-volatile-p t)))
           (query (state)
             (when (cte-expression-volatile-p (getf state :window-validation-keys))
               (return-from cte-query-volatile-p t))
             (dolist (definition (getf state :ctes))
               (query (sql-cte-prepared definition)))
             (when (getf state :set-operation)
               (query (getf state :left))
               (query (getf state :right)))
             (visit-prepared-query-local-expressions #'inspect-expression state)
             (unless (getf state :set-operation)
               (dolist (relation (getf state :source-relations (getf state :relations)))
                 (when (getf relation :subquery-prepared)
                   (query (getf relation :subquery-prepared)))))))
    (declare (dynamic-extent #'inspect-expression))
    (query prepared))
  nil)

(defun wrap-query-cte-plan (tree prepared)
  (if (getf prepared :ctes) (list :with-ctes (getf prepared :ctes) tree) tree))

(defun reference-filter-target-p (body)
  "Common fences for pushing a reference filter into a view or CTE.
Like subquery_is_pushdown_safe, preserve OFFSET even with no LIMIT."
  (not (or (getf body :set-operation) (getf body :aggregate-p)
           (getf body :has-having) (getf body :windows) (getf body :window-keys)
           (getf body :set-functions) (getf body :distinct)
           (getf body :limit) (getf body :offset))))

(defun cte-reference-filter-p (form relation)
  (let* ((offset (getf relation :offset))
         (end (+ offset (getf relation :width))))
    (not (some-local-plan-expression
          (lambda (node walk)
            (declare (ignore walk))
            (case (first node)
              ((:subplan :outer-ref :window-ref :whole-row :tableoid) t)
              (:col (not (< offset (second node) (1+ end))))
              (otherwise (cte-volatile-call-p node))))
          form))))

(defun substitute-query-output-columns (form relation targets)
  "Replace reference-local Vars with the producing query's target expressions."
  (cond ((atom form) form)
        ((eq (first form) :col)
         (copy-tree (getf (nth (- (second form) (getf relation :offset) 1) targets)
                          :expr)))
        (t (map-local-expression-operands
            (lambda (operand) (substitute-query-output-columns operand relation targets)) form))))

(defun cte-reference-producer-tree (tree qual)
  (cond ((null qual) tree)
        ((eq (first tree) :with-ctes)
         (list :with-ctes (second tree) (cte-reference-producer-tree (third tree) qual)))
        ((eq (first tree) :sort)
         (list :sort (second tree) (cte-reference-producer-tree (third tree) qual)))
        ((eq (first tree) :project)
         (list :project (second tree) (list :filter qual (third tree))))
        (t (error "CTE reference filter crossed an unsupported query boundary"))))

(defun make-cte-reference-plan (definition filter)
  "Give each unshared reference its own tree and execution counters."
  (let* ((producer (query-plan-physical (sql-cte-plan definition)))
         (tree (copy-tree (cte-reference-producer-tree producer filter)))
         (plan (%make-query-plan :physical tree :logical tree :prepared (sql-cte-prepared definition))))
    (map-query-plan-nodes
     (lambda (node) (setf (gethash node (query-plan-metadata plan)) (make-plan-node-metadata)))
     tree)
    plan))

(defun plan-cte-reference-filters (prepared)
  "Push local filters into eligible CTE references without flattening joins."
  (let ((where (and (inner-joins-only-p (getf prepared :joins)) (getf prepared :where)))
        (conjuncts nil))
    (dolist (relation (getf prepared :relations))
      (let ((definition (getf relation :cte)))
        (when (and definition (not (getf relation :cte-worktable))
                   (not (sql-cte-shared-p definition)))
          (let* ((body (sql-cte-prepared definition))
                 (filter
                   (when (and where (reference-filter-target-p body))
                     (unless conjuncts (setf conjuncts (where-conjuncts where)))
                     (let ((quals (remove-if-not (lambda (form) (cte-reference-filter-p form relation))
                                                 conjuncts)))
                       (when quals
                         (substitute-query-output-columns (conjoin-quals quals) relation (getf body :targets)))))))
            (setf (getf relation :cte-reference-plan) (make-cte-reference-plan definition filter)))))))
  prepared)

(defun query-cte-relations (prepared)
  (mapcan (lambda (definition)
            (when (sql-cte-plan definition)
              (copy-list (getf (query-plan-prepared (sql-cte-plan definition)) :relations))))
          (getf prepared :ctes)))
