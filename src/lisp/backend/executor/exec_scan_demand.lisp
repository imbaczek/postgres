;;;; Source column proofs shared by covering indexes, TOAST and wire projections.

(in-package #:pg)

(defun bound-scan-parameter-p (expr)
  "An already bound parameter needs no columns from the scanned heap row.
Outer references and other runtime key expressions still require full fetch."
  (and (consp expr) (eq (first expr) :parameter)
       (integerp (second expr)) (vectorp *query-parameter-values*)
       (<= 1 (second expr) (length *query-parameter-values*))))

(defun walk-toast-demand-expression (expression demand-column mode)
  "Record known column dependencies, returning NIL if the expression needs full fetch."
  (labels ((walk (node)
             (and (consp node)
                  (case (first node)
                    ((:const :bool) t)
                    (:parameter (or (member mode '(:update :wire))
                                    (and (eq mode :select) (bound-scan-parameter-p node))))
                    (:col (funcall demand-column (second node)))
                    (:assignment (and (eq mode :update) (walk (second node))))
                    ((:cast :not :is-null :is-bool :unary :and :or :concat :binop)
                     (every (lambda (position) (walk (nth position node)))
                            (local-expression-operand-shape (first node))))
                    (:func (and (eq mode :select) (listp (third node)) (every #'walk (third node))))
                    (otherwise nil)))))
    (declare (dynamic-extent #'walk))
    (walk expression)))

(defun planner-order-expression (entry targets)
  "Resolve an ORDER BY alias or ordinal to its analyzed target expression."
  (let ((expression (car entry)))
    (if (eq (first expression) :sort-output)
        (getf (nth (1- (second expression)) targets) :expr)
        expression)))

(defun aggregate-source-demand-p (descriptor)
  "These descriptors enumerate every source expression used by the aggregate."
  (let ((kind (getf descriptor :kind)))
    (and (member kind '(:count :count-expr :sum :avg :min :max :array-agg))
         (or (eq kind :count) (getf descriptor :input)))))

(defun aggregate-input-expressions (descriptor)
  "All expressions evaluated against source rows before grouping."
  (remove nil (list* (getf descriptor :input) (getf descriptor :aggregate-filter)
                     (getf (getf descriptor :aggregate-sort) :order-inputs))))

(defun index-only-scan-demand (table prepared)
  "Collect every heap attribute this scan may consume, including filter
rechecks and unprojected sort keys. Unknown consumers require a heap
row. Like check_index_only, return a proof even for an empty demand."
  (when (and (getf prepared :targets)
             (not (or (getf prepared :joins) (getf prepared :windows)
                      (getf prepared :set-functions) (getf prepared :sublinks)
                      (getf prepared :distinct-on-indices))))
    (let ((slots nil)
          (targets (getf prepared :targets))
          (width (length (pg-class-columns table))))
      (labels ((record (slot)
                 (when (and (integerp slot) (<= 1 slot width))
                   (pushnew slot slots)
                   t))
               (walk (expr) (walk-toast-demand-expression expr #'record :select))
               (aggregate (descriptor)
                 (and (aggregate-source-demand-p descriptor)
                      (every #'walk (aggregate-input-expressions descriptor)))))
        (declare (dynamic-extent #'record #'walk #'aggregate))
        (when (and (or (null (getf prepared :where)) (walk (getf prepared :where)))
                   (if (getf prepared :aggregate-p)
                       (and (every #'walk (getf prepared :group-keys))
                            (= (getf prepared :aggregate-count 0) (length (getf prepared :aggregates)))
                            (every #'aggregate (getf prepared :aggregates)))
                       (and (every (lambda (target) (walk (getf target :expr))) targets)
                            (every (lambda (entry) (walk (planner-order-expression entry targets)))
                                   (getf prepared :order)))))
          (cons table slots))))))
