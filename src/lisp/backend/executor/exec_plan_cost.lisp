;;;; exec_plan_cost.lisp -- Query plan cost and row estimates.

(in-package #:pg)

(defun explain-sort-input-table (node relations)
  "Find the base scan for an input whose width can be approximated from its heap."
  (case (first node)
    ((:seq-scan :index-scan :index-only-scan :bitmap-heap-scan)
     (getf (nth (second node) relations) :table))
    (:project
     (when (every (lambda (target) (eq (first (getf target :expr)) :col)) (second node))
       (explain-sort-input-table (third node) relations)))
    (:window-input (explain-sort-input-table (third node) relations))
    ((:limit :filter) (explain-sort-input-table (third node) relations))))

(defun explain-scan-filter-estimates (node rows startup total relations)
  "Estimate the separate filter on a base scan and charge its CPU cost."
  (let* ((child (third node))
         (kind (first child)))
    (when (and rows total (member kind '(:seq-scan :index-scan :index-only-scan :bitmap-heap-scan)))
      (when (implied-equality-filter-p node)
        (return-from explain-scan-filter-estimates
          (values (implied-equality-rows rows) startup
                  (+ total (* rows 0.0025d0 (or (scalar-expression-cost-units (second node)) 1))))))
      (let* ((conjuncts (where-conjuncts (second node)))
             (indexed-p (member kind '(:index-scan :index-only-scan)))
             (relation (nth (second child) relations))
             (table (getf relation :table))
             (input-rows (if (and table indexed-p (getf relation :path))
                             (select-scan-path-row-estimate table (getf relation :path))
                             rows))
             (index-quals (when indexed-p (where-conjuncts (fifth child))))
             (covered-p (and indexed-p conjuncts
                             (subsetp conjuncts index-quals :test #'equal)))
             (output-rows
               (cond (covered-p rows)
                     (table
                      (let ((selectivity (planner-filter-selectivity-with-routines table conjuncts))
                            (base-rows (if (eq kind :seq-scan) rows (table-row-estimate table))))
                        (when selectivity (min rows (max 1 (round (* base-rows selectivity)))))))))
             (adjustment (planner-routine-filter-cost-adjustment conjuncts index-quals)))
        (if adjustment
            (values output-rows startup
                    (+ total (* input-rows adjustment)
                       (planner-filter-cpu-cost input-rows (length conjuncts))))
            output-rows)))))

(defun explain-filter-estimates (node rows startup total relations)
  "Cost base filters and routine predicates evaluated on another node's output."
  (let ((child (third node))
        (qual (second node)))
    (if (member (first child) '(:seq-scan :index-scan :index-only-scan :bitmap-heap-scan))
        (explain-scan-filter-estimates node rows startup total relations)
        (when rows
          (let ((selectivity (explain-boolean-qual-estimates qual)))
            (when selectivity
              (let ((output-rows (max 1 (round (* rows selectivity))))
                    (cost (explain-stored-scalar-cost (list qual))))
                (if (and total cost)
                    (values output-rows startup (+ total (* rows cost)))
                    output-rows))))))))

(defun explain-group-row-estimate (node rows relations)
  "Use the analyzed distinct count for one grouping column of a full heap scan."
  (let ((keys (second node))
        (child (fourth node)))
    (when (and rows (eq (first child) :seq-scan)
               (consp keys) (null (rest keys)) (eq (caar keys) :col))
      (explain-column-groups (explain-sort-input-table child relations) (second (first keys)) rows))))

(defparameter +hash-aggregate-entry-overhead-bytes+ 128)

(defun hash-aggregate-entry-size (key values origins)
  "Compute the work-memory charge used by the hash aggregate."
  (+ +hash-aggregate-entry-overhead-bytes+
     (query-spill-record-size (list key values (datum-origins-for-spill origins)))))

(defparameter +hash-aggregate-partition-count+ 16)

(defun explain-hash-overflow-cost (rows groups capacity table)
  "Estimate the initial overflow file and subsequent partition passes.
Like cost_agg in costsize.c, estimate recursion from batches and fan-out.
The native executor writes one overflow file before yielding and repartitions
afterward. Assume uniform groups and use heap width as a spill-volume proxy."
  (if (>= capacity groups)
      (values 0.0d0 0.0d0)
      (let* ((overflow-groups (- groups capacity))
             (overflow-rows (* rows (/ overflow-groups groups)))
             (depth (max 1 (ceiling (log (ceiling overflow-groups capacity)
                                         +hash-aggregate-partition-count+))))
             (direction-cost (+ (ceiling (* overflow-rows (explain-heap-row-width table)) 8192)
                                (* 0.01d0 overflow-rows))))
        (values direction-cost (* 2 (1+ depth) direction-cost)))))

(defun explain-hash-aggregate-estimates (node rows total relations)
  "Cost COUNT aggregation, including modeled overflow for one integer key."
  (let* ((keys (second node))
         (groups (if keys (explain-group-row-estimate node rows relations) 1)))
    (unless (and groups rows total)
      (return-from explain-hash-aggregate-estimates groups))
    ;; cost_agg in costsize.c charges COUNT transitions and hashing
    ;; before the first output, and one tuple cost per emitted group.
    (let* ((base-start (+ total (* 0.0025d0 rows (+ (third node) (length keys)))))
           (base-total (+ base-start (* 0.01d0 groups))))
      (unless keys
        (return-from explain-hash-aggregate-estimates (values groups base-start base-total)))
      (let ((type (expr-type (first keys))))
        (if (and (member type '(:int2 :int4 :int8)) (not *datum-origin-capture*))
            (let* ((entry-size
                     (loop for value in (list (- (ash 1 63)) +null+)
                           maximize (hash-aggregate-entry-size
                                     (list (sql-group-value-key value type)) (list value) nil)))
                   (capacity (max 1 (floor (effective-query-work-memory-bytes) entry-size)))
                   (table (explain-sort-input-table (fourth node) relations)))
              (multiple-value-bind (spill-start spill-total)
                  (explain-hash-overflow-cost rows groups capacity table)
                (values groups (+ base-start spill-start) (+ base-total spill-total))))
            groups)))))

(defun explain-sorted-aggregate-estimates (node rows total relations)
  "Estimate simple integer SUM with the default transition and comparison costs."
  (let* ((keys (second node))
         (descriptors (third node))
         (groups (if keys (explain-group-row-estimate node rows relations) 1)))
    (unless (and groups rows total
                 (every (lambda (descriptor)
                          (let ((input (getf descriptor :input)))
                            (and (eq (getf descriptor :kind) :sum)
                                 (eq (first input) :col)
                                 (member (expr-type input) '(:int2 :int4)))))
                        descriptors))
      (return-from explain-sorted-aggregate-estimates groups))
    (let ((per-row (* 0.0025d0 (+ (length descriptors) (length keys))))
          (output-cost (* 0.01d0 groups)))
      (if keys
          (let ((table (explain-sort-input-table (fourth node) relations)))
            (unless table (return-from explain-sorted-aggregate-estimates groups))
            ;; cost_agg in costsize.c separates output tuple CPU from
            ;; transition and grouping work. Native grouping sorts first,
            ;; then reads through the first group before it can emit a row.
            (multiple-value-bind (sort-rows sort-start sort-total)
                (explain-sort-cost total rows rows table)
              (declare (ignore sort-rows))
              (let* ((first-group (/ rows groups))
                     (extract (/ (- sort-total sort-start) (max 1 rows)))
                     (startup (+ sort-start (* per-row first-group)
                                 (* extract (min rows (1+ first-group))))))
                (values groups startup (+ sort-total (* per-row rows) output-cost)))))
          (let ((startup (+ total (* per-row rows))))
            (values groups startup (+ startup output-cost)))))))

(defun explain-stored-project-set-estimates (node rows startup total)
  "Cost admitted stored SETOF calls following C's FunctionScan and ProjectSet paths."
  (let ((calls (second node)))
    (unless (and rows calls (every (lambda (call) (getf (cdddr call) :routine-rows)) calls))
      (return-from explain-stored-project-set-estimates nil))
    (let* ((multiplier
             (clamp-routine-row-estimate (reduce #'max calls :key (lambda (call) (getf (cdddr call) :routine-rows)))))
           (out-rows (max 1 (round (* rows multiplier))))
           (costs (mapcar (lambda (call) (getf (cdddr call) :routine-cost)) calls))
           (argument-cost (explain-stored-scalar-cost (mapcar #'third calls)))
           (call-cost (when (and argument-cost (notany #'sb-ext:float-infinity-p costs))
                        (+ argument-cost (* 0.0025d0 (reduce #'+ costs :initial-value 0.0d0))))))
      (cond ((null call-cost) out-rows)
            ((and (eq (first (third node)) :result)
                  (every (lambda (call) (getf (cdddr call) :materialize-routine-set-p)) calls))
             (values out-rows call-cost (+ call-cost (* 0.01d0 out-rows))))
            (total
             (values out-rows startup
                     (+ total (* rows (+ 0.01d0 call-cost)) (* 0.005d0 (- out-rows rows)))))
            (t out-rows)))))

(defun propagate-explain-plan-estimates (plan)
  "Propagate row estimates and modeled child costs for EXPLAIN.
Projections add declared routine CPU costs. Subquery wrappers carry the
input cost. Nodes with unmodeled work do not publish a total cost."
  (labels ((visit (node)
             (let* ((metadata (gethash node (query-plan-metadata plan)))
                    (children (mapcar #'visit (physical-plan-node-children node)))
                    (input (first children)))
               (multiple-value-bind (rows startup total)
                   (node-estimates node metadata children input)
                 (setf (plan-node-metadata-estimated-rows metadata) rows
                       (plan-node-metadata-estimated-startup-cost metadata) startup
                       (plan-node-metadata-estimated-cost metadata) total))
               metadata))
           (node-estimates (node metadata children input)
             (let ((rows (and input (plan-node-metadata-estimated-rows input)))
                   (startup (and input (plan-node-metadata-estimated-startup-cost input)))
                   (total (and input (plan-node-metadata-estimated-cost input))))
               (case (first node)
                 (:result (values 1 0.0d0 0.01d0))
                 (:project (explain-projection-estimates (second node) rows startup total))
                 (:subquery-scan (values rows startup total))
                 (:project-set (explain-stored-project-set-estimates node rows startup total))
                 (:with-ctes rows)
                 (:filter
                  (explain-filter-estimates
                   node rows startup total (getf (query-plan-prepared plan) :relations)))
                 (:hash-join
                  (explain-hash-join-estimates node input (second children)
                                               (getf (query-plan-prepared plan) :relations)))
                 (:merge-join
                  (let ((initial (plan-node-metadata-estimated-startup-cost (second children))))
                    (values (getf (second node) :rows)
                            (when (and startup initial) (+ startup initial))
                            (when (and total initial) (+ total initial (getf (second node) :run-cost))))))
                 (:nested-loop-join
                  (explain-nested-loop-estimates node input (second children)
                                                 (getf (query-plan-prepared plan) :relations)))
                 (:window-input
                  (let ((cost (and total (window-key-cost (second node) rows))))
                    (if cost (values rows startup (+ total cost)) rows)))
                 (:window
                  (let* ((stage (second node))
                         ;; Each WindowAgg preserves the underlying columns and shared
                         ;; key slots, even when it needs another blocking sort.
                         (source (loop for child = (third node) then (third child)
                                       while (eq (first child) :window)
                                       finally (return child)))
                         (table (when total
                                  (explain-sort-input-table
                                   source (getf (query-plan-prepared plan) :relations)))))
                    (explain-window-cost stage rows startup total table
                                         (when (eq (first source) :window-input) (second source)))))
                 (:hash-aggregate
                  (explain-hash-aggregate-estimates
                   node rows total (getf (query-plan-prepared plan) :relations)))
                 (:sorted-aggregate
                  (explain-sorted-aggregate-estimates
                   node rows total (getf (query-plan-prepared plan) :relations)))
                 (:limit
                  (when rows
                    (let* ((offset (if (integerp (fifth node)) (max 0 (fifth node)) 0))
                           (available (max 0 (- rows offset)))
                           (count (if (integerp (second node))
                                      (min available (max 1 (second node)))
                                      available)))
                      ;; preprocess_limit floors the requested estimate at
                      ;; one. adjust_limit_rows_costs prorates the run cost.
                      (values (max 1 count) startup
                              (when total
                                (if (plusp rows)
                                    (+ startup (* (- total startup) (/ (min rows (+ count offset)) rows)))
                                    total))))))
                 ((:sort :top-n)
                  (when rows
                    (let* ((limit (and (eq (first node) :top-n) (third node)))
                           (output-rows (if limit (max 1 (min rows limit)) rows))
                           (table (and total (not (eql limit 0))
                                       (every (lambda (key) (member (caar key) '(:col :sort-output)))
                                              (second node))
                                       (explain-sort-input-table
                                        (physical-buffered-node-child node)
                                        (getf (query-plan-prepared plan) :relations)))))
                      (if table
                          (explain-sort-cost total rows output-rows table)
                          output-rows))))
                 (:append
                  ;; cost_append uses the first child's startup cost and
                  ;; charges half the CPU tuple cost per output row.
                  (let ((output-rows (sum-child-estimates children #'plan-node-metadata-estimated-rows))
                        (child-cost (sum-child-estimates children #'plan-node-metadata-estimated-cost)))
                    (if (and output-rows child-cost)
                        (values output-rows startup (+ child-cost (* 0.005d0 output-rows)))
                        output-rows)))
                 (otherwise
                  (values (plan-node-metadata-estimated-rows metadata)
                          (plan-node-metadata-estimated-startup-cost metadata)
                          (plan-node-metadata-estimated-cost metadata))))))
           (sum-child-estimates (children accessor)
             (when (and children (every accessor children))
               (reduce #'+ children :key accessor))))
    (visit (query-plan-physical plan))))

(defun explain-bitmap-input-estimates (plan table node input)
  "Each subtree finishes before the heap can return a row. Its estimated
total covers all index work below it and no heap reads."
  (let ((meta (gethash node (query-plan-metadata plan)))
        (cost (bitmap-input-cost table input)))
    (setf (plan-node-metadata-estimated-rows meta) (max 1 (round (* (table-row-estimate table)
                                                                    (select-scan-path-selectivity input))))
          (plan-node-metadata-estimated-startup-cost meta) cost
          (plan-node-metadata-estimated-cost meta) cost)
    (unless (eq (first node) :bitmap-index-scan)
      (loop for child in (rest node) for path in (select-scan-path-key input)
            do (explain-bitmap-input-estimates plan table child path)))))

(defun finish-query-plan (prepared registered logical physical alternatives)
  "Install one relation domain and metadata map after all child trees are rebased."
  ;; Registration IDs identify relations across local child handles; metadata
  ;; remains tied to each physical node for independent instrumentation.
  (setf registered (append registered (query-cte-relations prepared)
                           (routine-partition-readers prepared))
        logical (when logical (wrap-query-cte-plan logical prepared))
        physical (wrap-query-cte-plan physical prepared))
  (setf registered
        (mapcar (lambda (relation)
                  (unless (getf relation :registration-id)
                    (setf (getf relation :registration-id) (gensym "RELATION-")))
                  relation)
                registered))
  (setf (getf prepared :relations) registered)
  (let ((plan (%make-query-plan :logical logical :physical physical
                                :alternatives alternatives :prepared prepared)))
    ;; Uninstrumented portal plans omit their logical trees.
    ;; Admission still consults the map when it downgrades an index scan.
    (unless logical (return-from finish-query-plan plan))
    (let ((nodes (collect-query-plan-nodes physical)))
      (dolist (node nodes)
        (setf (gethash node (query-plan-metadata plan)) (make-plan-node-metadata)))
      (dolist (node nodes)
        (let ((metadata (gethash node (query-plan-metadata plan))))
          (when (member (first node) '(:seq-scan :index-scan :index-only-scan :bitmap-heap-scan) :test #'eq)
            (let* ((relation (nth (second node) registered))
                   (path (getf relation :path)))
              (when (and *explain-estimates-p* (not (getf relation :virtual-p)))
                (when (eq (first node) :bitmap-heap-scan)
                  (explain-bitmap-input-estimates plan (getf relation :table) (fourth node) (select-scan-path-key path)))
                (multiple-value-bind (cost rows startup)
                    (select-scan-path-cost (getf relation :table) path)
                  (setf (plan-node-metadata-estimated-rows metadata) (max 1 (round rows))
                        (plan-node-metadata-estimated-cost metadata) cost
                        (plan-node-metadata-estimated-startup-cost metadata) startup)))
              (setf (plan-node-metadata-selection-rule metadata)
                    (cond ((eq (select-scan-path-kind path) :seq-scan) :sequential-fallback)
                          ((eq (select-scan-path-kind path) :bitmap-heap-scan) :bitmap)
                          ((select-scan-path-range path)
                           (if (select-index-range-ordered-p (select-scan-path-range path))
                               :ordered-index :range-index))
                          ((select-scan-path-parameter-expr path) :parameterized-equality-index)
                          (t :equality-index))))))))
    (when *explain-estimates-p* (propagate-explain-plan-estimates plan))
    plan))
