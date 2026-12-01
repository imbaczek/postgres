;;;; exec_plan_cost.lisp -- Query plan cost and row estimates.

(in-package #:pg)

(defun explain-sort-input-table (node relations)
  "Find the base scan for an input whose width can be approximated from its heap."
  (case (first node)
    ((:seq-scan :index-scan)
     (getf (nth (second node) relations) :table))
    (:project
     (when (every (lambda (target) (eq (first (getf target :expr)) :col)) (second node))
       (explain-sort-input-table (third node) relations)))
    (:window-input
     (when (every (lambda (key) (member (first key) '(:col :const))) (second node))
       (explain-sort-input-table (third node) relations)))
    ((:limit :filter) (explain-sort-input-table (third node) relations))))

(defconstant +query-sort-merge-fan-in+ 32)

(defun explain-heap-row-width (table)
  (/ (* 8192 (table-page-estimate table)) (max 1 (table-row-estimate table))))

(defun explain-sort-cost (input-cost rows output-rows table)
  "Estimate comparison CPU, temporary page transfers, and output CPU.
cost_tuplesort in optimizer/path/costsize.c supplies the comparison and
extraction model. Native work memory charges include record containers.
Heap bytes per row approximate the payload for a direct scan or
column-only projection. Estimate run counts from retained record bytes and
charge sequential I/O for the payload on each estimated merge pass."
  (let* ((tuples (max 2 rows))
         (memory (max 1 (effective-query-work-memory-bytes)))
         (heap-width (explain-heap-row-width table))
         (record-width (+ heap-width (query-spill-record-size #(0 #() #()))))
         (input-bytes (* rows record-width))
         (spills (>= (* output-rows record-width) memory))
         (bounded (and (< output-rows rows) (not spills)
                       (or (> tuples (* 2 output-rows)) (> input-bytes memory))))
         (comparison-width (if bounded (max 2 (* 2 output-rows)) tuples))
         (io-cost
           (if spills
               (let* ((runs (max 2 (ceiling input-bytes memory)))
                      (fan-in (min +query-sort-merge-fan-in+
                                   (max 2 (floor memory record-width))))
                      (passes (max 1 (ceiling (log runs fan-in)))))
                 (* 2 (ceiling (* rows heap-width) 8192) passes))
               0))
         (startup (+ input-cost (* 0.005d0 tuples (log comparison-width 2.0d0)) io-cost)))
    (values output-rows startup (+ startup (* 0.0025d0 output-rows)))))

(defun explain-window-cost (stage rows startup total table)
  "Cost ranking windows that emit rows without buffering peers or partitions.
Following cost_windowagg in costsize.c, charge each window function, key
comparison, and output tuple. A required internal sort is blocking."
  (let ((functions (getf stage :functions)))
    (unless (and rows total
                 (every (lambda (function)
                          (member (getf function :kind) '(:row-number :rank :dense-rank)))
                        functions))
      (return-from explain-window-cost rows))
    (when (getf stage :sort-required)
      (unless table (return-from explain-window-cost rows))
      (multiple-value-setq (rows startup total) (explain-sort-cost total rows rows table)))
    (let ((operators (+ (length functions) (length (getf stage :partition))
                        (length (getf stage :order)))))
      (values rows startup (+ total (* rows (+ 0.01d0 (* 0.0025d0 operators))))))))

(defun explain-equality-join-mcv-selectivity (left-stats right-stats left-mcv right-mcv)
  "Combine exact common-value matches and C's residual eqjoinsel_inner estimate."
  (let ((matches 0) (matched-product 0.0d0)
                    (left-unmatched 0.0d0)
                    (right-unmatched
                      (loop for (value . frequency) in right-mcv
                            unless (assoc value left-mcv :test #'analyze-statistics-value-equal-p) sum frequency)))
    (dolist (entry left-mcv)
      (let ((match (assoc (car entry) right-mcv :test #'analyze-statistics-value-equal-p)))
        (if match
            (progn (incf matches)
                   (incf matched-product (* (cdr entry) (cdr match))))
            (incf left-unmatched (cdr entry)))))
    (flet ((residual (stats common)
             (max 0.0d0 (- 1.0d0 (pg-column-statistics-null-fraction stats)
                           (reduce #'+ common :key #'cdr :initial-value 0.0d0))))
           (contribution (unmatched other-unmatched residual other-residual other-distinct other-common)
             (+ (if (> other-distinct other-common)
                    (/ (* unmatched other-residual) (- other-distinct other-common))
                    0.0d0)
                (if (> other-distinct matches)
                    (/ (* residual (+ other-residual other-unmatched)) (- other-distinct matches))
                    0.0d0))))
      (let ((left-residual (residual left-stats left-mcv))
            (right-residual (residual right-stats right-mcv)))
        (min 1.0d0
             (+ matched-product
                (min (contribution left-unmatched right-unmatched left-residual right-residual
                                   (pg-column-statistics-distinct-count right-stats) (length right-mcv))
                     (contribution right-unmatched left-unmatched right-residual left-residual
                                   (pg-column-statistics-distinct-count left-stats) (length left-mcv)))))))))

(defun planner-join-base-scan (node)
  "Recognize an input with unchanged base-table column numbering."
  (loop while (eq (first node) :filter) do (setf node (third node)))
  (when (member (first node) '(:seq-scan :index-scan)) node))

(defun planner-join-distinct-estimate (statistics rows table)
  "Use C's default distinct count, capped by a known input cardinality."
  (max 1 (if statistics
             (pg-column-statistics-distinct-count statistics)
             (min 200 (or rows (table-row-estimate table))))))

(defun explain-equality-join-selectivity (join left right relations &optional left-rows right-rows require-statistics-p)
  "Estimate typed equality without applying a full-table distribution to a filtered input."
  (let ((offsets (equality-join-key-offsets
                  join (getf join :qual)
                  (lambda (left right)
                    (or (and (eq left right) (hash-join-key-type-p left))
                        (and (member left '(:int2 :int4 :int8))
                             (member right '(:int2 :int4 :int8)))
                        (and (member left '(:text :varchar))
                             (member right '(:text :varchar))))))))
    (when offsets
      (let* ((left-scan (planner-join-base-scan left))
             (right-scan (planner-join-base-scan right))
             (left-relation (when left-scan (nth (second left-scan) relations)))
             (right-relation (when right-scan (nth (second right-scan) relations)))
             (left-table (getf left-relation :table))
             (right-table (getf right-relation :table)))
        (when (and left-table right-table)
          (let* ((left-attnum (- (1+ (car offsets))
                                 (if (getf join :reordered) (getf left-relation :offset 0) 0)))
                 (left-stats (when (eq (first left) :seq-scan)
                               (table-statistics-column left-table left-attnum)))
                 (right-stats (when (eq (first right) :seq-scan)
                                (table-statistics-column right-table (1+ (cdr offsets)))))
                 (left-mcv (when left-stats (pg-column-statistics-most-common-values left-stats)))
                 (right-mcv (when right-stats (pg-column-statistics-most-common-values right-stats))))
            (when (and require-statistics-p (not (and left-stats right-stats)))
              (return-from explain-equality-join-selectivity nil))
            (if (and left-mcv right-mcv)
                (explain-equality-join-mcv-selectivity left-stats right-stats left-mcv right-mcv)
                ;; eqjoinsel_inner uses the non-NULL fraction of each input and
                ;; the greater distinct count when paired MCV lists are absent.
                (/ (* (if left-stats (- 1.0d0 (pg-column-statistics-null-fraction left-stats)) 1.0d0)
                      (if right-stats (- 1.0d0 (pg-column-statistics-null-fraction right-stats)) 1.0d0))
                   (max (planner-join-distinct-estimate left-stats left-rows left-table)
                        (planner-join-distinct-estimate right-stats right-rows right-table))))))))))

(defun explain-hash-join-estimates (node outer inner relations)
  "Estimate input, hash and match work, including spill before the first output."
  (let* ((join (second node))
         (outer-rows (plan-node-metadata-estimated-rows outer))
         (inner-rows (plan-node-metadata-estimated-rows inner))
         (outer-cost (plan-node-metadata-estimated-cost outer))
         (inner-cost (plan-node-metadata-estimated-cost inner)))
    (when (and outer-rows inner-rows)
      (let* ((selectivity (or (explain-equality-join-selectivity
                               join (third node) (fourth node) relations outer-rows inner-rows) 0.01d0))
             (rows (max (case (getf join :type)
                          (:left outer-rows) (:right inner-rows) (:full (max outer-rows inner-rows)) (t 1))
                        (round (* outer-rows inner-rows selectivity))))
             (spill-pages (getf join :hash-spill-pages)))
        (if (and outer-cost inner-cost)
            (let* ((input-cost (+ outer-cost inner-cost (* 0.02d0 (+ outer-rows inner-rows))))
                   (build-left-p (getf join :build-left-p))
                   (probe (if build-left-p inner outer))
                   (build-cost (if build-left-p outer-cost inner-cost))
                   (build-rows (if build-left-p outer-rows inner-rows)))
              (values rows
                      (if spill-pages
                          (+ input-cost spill-pages)
                          (+ build-cost (* 0.02d0 build-rows)
                             (or (plan-node-metadata-estimated-startup-cost probe) 0.0d0)))
                      (+ input-cost (* 2 (or spill-pages 0)) (* 0.01d0 rows))))
            rows)))))

(defun explain-nested-loop-estimates (node outer inner relations)
  "Estimate independent Cartesian and simple equality nested loops."
  (let* ((join (second node))
         (qual (getf join :qual))
         (left (third node))
         (right (fourth node))
         (outer-rows (plan-node-metadata-estimated-rows outer))
         (inner-rows (plan-node-metadata-estimated-rows inner)))
    (when (and outer-rows inner-rows
               (member (getf join :type) '(:inner :cross))
               (not (physical-join-rescans-inner-p join right)))
      (let* ((cartesian-p (or (null qual) (and (eq (first qual) :bool) (eq (second qual) t))))
             (selectivity (if cartesian-p 1 (explain-equality-join-selectivity join left right relations outer-rows inner-rows))))
        (when selectivity
          (let* ((candidates (* outer-rows inner-rows))
                 (rows (if cartesian-p candidates (max 1 (round (* candidates selectivity)))))
                 (relation (when (member (first right) '(:seq-scan :index-scan))
                             (nth (second right) relations)))
                 (outer-total (plan-node-metadata-estimated-cost outer)))
            (if (and outer-total (plan-node-metadata-estimated-cost inner)
                     (getf relation :table) (getf relation :path))
                (values rows
                        (+ (plan-node-metadata-estimated-startup-cost outer)
                           (plan-node-metadata-estimated-startup-cost inner))
                        (+ outer-total
                           (nested-loop-inner-path-cost (getf relation :table) (getf relation :path) outer-rows)
                           (* (if cartesian-p 0.01d0 0.0125d0) candidates)))
                rows)))))))

(defun explain-scan-filter-estimates (node rows startup total relations)
  "Estimate the separate filter on a base scan and charge its CPU cost."
  (let* ((child (third node))
         (kind (first child)))
    (when (and rows total (member kind '(:seq-scan :index-scan)))
      (let* ((conjuncts (where-conjuncts (second node)))
             (indexed-p (eq kind :index-scan))
             (relation (nth (second child) relations))
             (table (getf relation :table))
             (input-rows (if (and table indexed-p (getf relation :path))
                             (select-scan-path-row-estimate table (getf relation :path))
                             rows))
             (covered-p (and indexed-p conjuncts
                             (subsetp conjuncts (where-conjuncts (fifth child)) :test #'equal)))
             (selectivity (when (and table (not covered-p))
                            (planner-filter-selectivity table conjuncts)))
             (output-rows (cond (covered-p rows)
                                (selectivity
                                 (let ((base-rows (if indexed-p (table-row-estimate table) rows)))
                                   (min rows (max 1 (round (* base-rows selectivity)))))))))
        (values output-rows startup (+ total (planner-filter-cpu-cost input-rows (length conjuncts))))))))

(defun explain-group-row-estimate (node rows relations)
  "Use the analyzed distinct count for one grouping column of a full heap scan."
  (let ((keys (second node))
        (child (fourth node)))
    (when (and rows (eq (first child) :seq-scan)
               (consp keys) (null (rest keys)) (eq (caar keys) :col))
      (let* ((table (explain-sort-input-table child relations))
             (statistics (when table (table-statistics-column table (second (first keys))))))
        (when statistics
          ;; Like estimate_num_groups in selfuncs.c, cap the number of groups
          ;; by the input rows. Native statistics count non-null values only.
          (max 1 (min rows (+ (pg-column-statistics-distinct-count statistics)
                              (if (plusp (pg-column-statistics-null-fraction statistics)) 1 0)))))))))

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

(defun propagate-explain-plan-estimates (plan)
  "Propagate row estimates and modeled child costs for EXPLAIN.
Projection and subquery wrappers carry the input cost until expression CPU
costs are modeled. Nodes with unmodeled work do not publish a total cost."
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
                 ((:project :subquery-scan) (values rows startup total))
                 (:with-ctes rows)
                 (:filter
                  (explain-scan-filter-estimates
                   node rows startup total (getf (query-plan-prepared plan) :relations)))
                 (:hash-join
                  (explain-hash-join-estimates node input (second children)
                                               (getf (query-plan-prepared plan) :relations)))
                 (:nested-loop-join
                  (explain-nested-loop-estimates node input (second children)
                                                 (getf (query-plan-prepared plan) :relations)))
                 (:window-input
                  (if (every (lambda (key) (member (first key) '(:col :const))) (second node))
                      (values rows startup total)
                      rows))
                 (:window
                  (let* ((stage (second node))
                         (table (when (and total (getf stage :sort-required))
                                  (explain-sort-input-table
                                   (third node) (getf (query-plan-prepared plan) :relations)))))
                    (explain-window-cost stage rows startup total table)))
                 (:hash-aggregate
                  (explain-hash-aggregate-estimates
                   node rows total (getf (query-plan-prepared plan) :relations)))
                 (:sorted-aggregate
                  (explain-sorted-aggregate-estimates
                   node rows total (getf (query-plan-prepared plan) :relations)))
                 (:limit
                  (when rows
                    (let ((count (min rows (max 1 (second node)))))
                      ;; preprocess_limit floors the requested estimate at
                      ;; one. adjust_limit_rows_costs prorates the run cost.
                      (values (max 1 count) startup
                              (when total
                                (if (plusp rows)
                                    (+ startup (* (- total startup) (/ count rows)))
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

(defun finish-query-plan (prepared registered logical physical alternatives)
  "Install one relation domain and metadata map after all child trees are rebased."
  ;; Registration IDs identify relations across local child handles; metadata
  ;; remains tied to each physical node for independent instrumentation.
  (setf registered (append registered (query-cte-relations prepared))
        logical (wrap-query-cte-plan logical prepared)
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
    (dolist (node (collect-query-plan-nodes physical))
      (let ((metadata (make-plan-node-metadata)))
        (when (member (first node) '(:seq-scan :index-scan) :test #'eq)
          (let* ((relation (nth (second node) registered))
                 (path (getf relation :path)))
            (when (and *explain-estimates-p* (not (getf relation :virtual-p)))
              (multiple-value-bind (cost rows startup)
                  (select-scan-path-cost (getf relation :table) path)
                (setf (plan-node-metadata-estimated-rows metadata) (max 1 (round rows))
                      (plan-node-metadata-estimated-cost metadata) cost
                      (plan-node-metadata-estimated-startup-cost metadata) startup)))
            (setf (plan-node-metadata-selection-rule metadata)
                  (cond ((eq (select-scan-path-kind path) :seq-scan) :sequential-fallback)
                        ((select-scan-path-range path)
                         (if (select-index-range-ordered-p (select-scan-path-range path))
                             :ordered-index :range-index))
                        ((select-scan-path-parameter-expr path) :parameterized-equality-index)
                        (t :equality-index)))))
        (setf (gethash node (query-plan-metadata plan)) metadata)))
    (when *explain-estimates-p* (propagate-explain-plan-estimates plan))
    plan))

(defun finish-select-plan-tree (input prepared physical-p &optional ordered-input-p)
  "Add final ordering and limit nodes to INPUT.
For sorted DISTINCT, omit ORDER BY keys pruned as constant from the final sort
as well. A physical ordered limit can use the bounded top-N node."
  (let ((order (unless ordered-input-p (getf prepared :order))))
    (when (and (getf prepared :distinct)
               (eq (select-distinct-plan-kind (getf prepared :targets) t) :sorted-distinct))
      (let ((keys (select-distinct-keys prepared)))
        (setf order (remove-if-not
                     (lambda (entry) (find (second (car entry)) keys :key #'second))
                     order))))
    (when order
      (setf input (list :sort order input)))
    (when (getf prepared :limit)
      (setf input
            (if (and physical-p order)
                (list :top-n order (getf prepared :limit) (third input))
                (list* :limit (getf prepared :limit) input
                       (when ordered-input-p (list (getf prepared :order)))))))
    input))

(defun plan-prepared-union (prepared)
  (let ((relations nil) (logical-arms nil) (physical-arms nil))
    (loop for arm in (list (getf prepared :left) (getf prepared :right))
          for coercions in (getf prepared :coercions)
          for child = (plan-prepared-select arm)
          for offset = (length relations)
          do (push (list coercions (rebase-select-plan-tree (query-plan-logical child) offset))
                   logical-arms)
             (push (list coercions (rebase-select-plan-tree (query-plan-physical child) offset))
                   physical-arms)
             (setf relations (append relations (getf (query-plan-prepared child) :relations))))
    (labels ((union-tree (arms physical-p)
               (let* ((arms (nreverse arms))
                      (definition (getf prepared :recursive-cte))
                      (tree (if definition
                                (list :recursive-union definition
                                      (second (first arms)) (second (second arms))
                                      (mapcar #'first arms))
                                (list :append arms))))
                 (when (and (not definition) (eq (getf prepared :set-operation) :union))
                   (setf tree (list (select-distinct-plan-kind (getf prepared :targets) physical-p)
                                    (select-distinct-keys prepared)
                                    tree)))
                 (finish-select-plan-tree tree prepared physical-p))))
      (finish-query-plan prepared relations (union-tree logical-arms nil)
                         (union-tree physical-arms t) nil))))
