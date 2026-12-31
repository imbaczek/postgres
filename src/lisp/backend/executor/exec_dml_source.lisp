;;;; Bind the source rows and evaluate expressions across nested query boundaries.

(in-package #:pg)

(defun call-with-dml-expression-evaluation (function)
  ;; Release enclosing leases before evaluation; child plans acquire their own
  ;; groups. Discharge remaining leases on exit before returning to mutation.
  (detach-select-index-scans)
  (unwind-protect (funcall function)
    (detach-select-index-scans)))

(defmacro with-dml-expression-evaluation (&body body)
  "Run a mutation expression between index lease detachments.
WITH-DETACHED-SELECT-INDEX-SCOPE hides the outer scan set. Here both
outer and nested scans stay visible for cleanup, including on THROW.
A local function with explicit stack lifetime avoids a heap closure per
row even when the shared cleanup function is compiled separately."
  (let ((evaluate (gensym "EVALUATE")))
    `(flet ((,evaluate () ,@body))
       (declare (dynamic-extent #',evaluate))
       (call-with-dml-expression-evaluation #',evaluate))))

(defun prepare-dml-source (ast target-scope)
  ;; Record the source query's lexical level so its LATERAL entries can report
  ;; forbidden target references without exposing that target as a usable input.
  (when ast
    (let ((*dml-source-target-scope* (cons (1+ *select-cte-level*) target-scope)))
      (prepare-select-internal ast nil))))

(defun shift-dml-source-expression (expression offset)
  (cond ((atom expression) expression)
        ((eq (first expression) :col)
         (let ((copy (copy-tree expression))) (incf (second copy) offset) copy))
        (t (map-local-expression-operands
            (lambda (part) (shift-dml-source-expression part offset)) expression))))

(defun extend-dml-source-scope (base source offset)
  (if (null source) base
      (let* ((source-scope (getf source :scope))
             (columns (mapcar (lambda (column)
                                (let ((copy (copy-select-column column)))
                                  (setf (select-column-expr copy)
                                        (shift-dml-source-expression (select-column-expr column) offset))
                                  copy))
                              (select-scope-columns source-scope)))
             (result base))
        (dolist (relation (select-scope-relations source-scope))
          (let ((copy (copy-select-relation relation)))
            (incf (select-relation-offset copy) offset)
            (setf result (extend-select-scope result copy))))
        (setf (select-scope-columns result) (append (select-scope-columns base) columns)
              (select-scope-width result) (+ offset (select-scope-width source-scope)))
        result)))

(defun make-dml-source-replay (plan)
  ;; The synthetic SELECT * projection is not the DML source environment:
  ;; JOIN USING can project fewer columns than the raw source slot layout.
  (let* ((relations (subquery-registered-relations plan))
         (frames *subquery-outer-frames*)
         (context *cte-execution-context*)
         (tree (query-plan-physical plan))
         (capture-p (and *datum-origin-capture* (eq (first tree) :project)
                         (simple-datum-origin-plan-p (third tree) relations t)))
         (input (let ((*cte-active-plan* plan) (*datum-origin-capture* capture-p))
                  (reconcile-query-plan-access-paths plan relations)
                  (make-physical-plan-iterator (if capture-p (third tree) tree) relations))))
    (let ((*datum-origin-capture* capture-p))
      (make-query-replay-store
       (make-sql-iterator
        (lambda ()
          (let ((*cte-active-plan* plan) (*subquery-outer-frames* frames)
                                         (*cte-execution-context* context) (*datum-origin-capture* capture-p))
            (multiple-value-bind (row present origins toast presence) (sql-iterator-next input)
              (declare (ignore toast))
              (values (when present (if capture-p row (cdr row))) present origins nil presence))))
        (lambda () (close-sql-iterator input)))))))

(defun dml-one-time-qualification-p (expression)
  "Recognize row-independent gates using C's is_pseudo_constant_clause rule."
  (not
   (some-local-plan-expression
    (lambda (node walk)
      (declare (ignore walk))
      (case (first node)
        ((:col :outer-ref :subquery-output :whole-row :tableoid) t)
        (:subplan
         (let ((descriptor (second node)))
           (values (or (not (member (sql-subplan-kind descriptor) '(:scalar :exists :array)))
                       (sql-subplan-depths descriptor))
                   t)))
        (:func (analyzed-function-volatile-p node))))
    expression)))

(defun prepare-joined-dml-qualifications (prepared)
  ;; Run after subplan planning, when correlation depths distinguish one-time
  ;; gates from qualifications that must be evaluated for each candidate.
  (when (getf prepared :dml-source)
    (let ((once nil) (rows nil))
      (dolist (clause (where-conjuncts (getf prepared :where)))
        (if (dml-one-time-qualification-p clause) (push clause once) (push clause rows)))
      (setf (getf prepared :dml-one-time-quals) (nreverse once)
            (getf prepared :dml-row-where)
            (reduce (lambda (left right) (list :and left right :type :bool :typmod -1))
                    (nreverse rows) :initial-value '(:bool t)))))
  prepared)

(defun dml-row-origins (tuple source-origins environment &optional slots)
  "Combine target and source metadata in the same slots as ENVIRONMENT."
  (unless (or (htup-origins tuple) source-origins)
    (return-from dml-row-origins nil))
  (let* ((target-origins (partition-parent-row slots (htup-origins tuple) nil))
         (target-width (length (or slots (htup-values tuple))))
         (result (make-array (length environment) :initial-element nil)))
    (when target-origins
      (replace result target-origins :end1 (min target-width (length target-origins))))
    (when source-origins
      (replace result source-origins :start1 target-width
                                     :end1 (min (length result) (+ target-width (length source-origins)))))
    result))
