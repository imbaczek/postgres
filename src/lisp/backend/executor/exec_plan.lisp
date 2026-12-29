;;;; exec_plan.lisp -- Query plan nodes and SELECT plan tree construction.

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

(defun internal-time-ticks->milliseconds (ticks)
  (* 1000.0d0 (/ ticks internal-time-units-per-second)))

(defun query-plan-sexp (plan)
  "Return the inspectable logical/physical plan artifact."
  (list :logical (query-plan-logical plan)
        :physical (query-plan-physical plan)
        :alternatives (query-plan-alternatives plan)))

(defun reorderable-inner-query-p (relations joins)
  (and (> (length relations) 1)
       (every (lambda (relation) (not (getf relation :virtual-p))) relations)
       (every (lambda (join)
                (member (getf join :type) '(:inner :cross)))
              joins)))

(defun relation-path-candidates (prepared relation-index joined-indices)
  (let* ((relations (getf prepared :relations))
         (relation (nth relation-index relations))
         (table (getf relation :table))
         (offset (getf relation :offset))
         (where-paths
           (loop for qual in (where-conjuncts (getf prepared :where))
                 append (index-paths-for-equality table qual offset)))
         (join-paths
           (when joined-indices
             (index-paths-for-relation-joins
              table relation-index relations joined-indices
              (getf prepared :joins)))))
    (cons (make-select-scan-path :kind :seq-scan)
          (append where-paths join-paths))))

(defun choose-greedy-select-paths (prepared)
  "Greedily add the cheapest INNER/CROSS relation, preserving source Var slots.

The bounded search follows joinrels.c's level-by-level idea without building
PostgreSQL's full join-relation graph. Each parameterized path can reference
only joined Vars. Join quals normally filter above the reordered tree. A
physical two-way nested loop can apply checked integer comparisons at the join."
  (let* ((relations (getf prepared :relations))
         (paths (make-array (length relations)))
         (remaining (loop for index below (length relations) collect index))
         (order '())
         (joined '())
         (outer-rows 1.0d0))
    (with-write-lock
      (loop while remaining
            do (let ((best-index nil)
                     (best-path nil)
                     (best-cost nil))
                 (dolist (index remaining)
                   (let* ((table (getf (nth index relations) :table))
                          (candidates
                            (relation-path-candidates prepared index joined))
                          (path (choose-cheapest-select-path
                                 table candidates outer-rows))
                          (cost (nested-loop-inner-path-cost
                                 table path outer-rows)))
                     (when (or (null best-cost) (< cost best-cost))
                       (setf best-index index
                             best-path path
                             best-cost cost))))
                 (setf (aref paths best-index) best-path
                       remaining (remove best-index remaining)
                       order (append order (list best-index))
                       joined (append joined (list best-index)))
                 (let ((table (getf (nth best-index relations) :table)))
                   (setf outer-rows
                         (min 1.0d12
                              (max 1.0d0
                                   (* outer-rows
                                      (max 1.0d-6
                                           (select-scan-path-row-estimate
                                            table best-path))))))))))
    (setf (getf prepared :join-order) order)
    (values (coerce paths 'list) order)))

(defun right-preserving-from-item-tail (join following)
  "Return the joins of a later comma item that must preserve right-hand rows."
  (when (getf join :from-item-start)
    (let ((item (loop for part in following
                      until (getf part :from-item-start) collect part)))
      (when (some (lambda (part) (member (getf part :type) '(:right :full))) item)
        item))))

(defun selected-function-source-rows (relation)
  "Use the retained child plan's row estimate only for a materialized routine in FROM."
  (let* ((plan (getf relation :subquery-plan))
         (calls (when plan (getf (query-plan-prepared plan) :set-functions)))
         (options (when (and calls (not (rest calls))) (cdddr (first calls)))))
    (when (getf options :materialize-routine-set-p)
      (let ((rows (getf options :routine-rows)))
        (when rows (clamp-routine-row-estimate rows))))))

(defun choose-source-order-select-paths (prepared)
  (let ((relations (getf prepared :relations))
        (joins (getf prepared :joins))
        (paths nil)
        (forced-sequential 0)
        (outer-rows 1.0d0))
    (with-write-lock
      (loop for relation in relations
            for index from 0
            for remaining on (cons nil joins)
            for item = (right-preserving-from-item-tail (first remaining) (rest remaining))
            for table = (getf relation :table)
            for offset = (getf relation :offset)
            do (when item (setf forced-sequential (1+ (length item))))
               (let ((path
                       (cond
                         ((or (plusp forced-sequential) (getf relation :virtual-p))
                          (make-select-scan-path :kind :seq-scan))
                         ((zerop index)
                          (choose-select-scan-path table prepared :column-offset offset))
                         (t (choose-join-inner-path table (first remaining) outer-rows offset)))))
                 (push path paths)
                 (when (plusp forced-sequential) (decf forced-sequential))
                 (setf outer-rows
                       (min 1.0d12
                            (max 1.0d0
                                 (* outer-rows
                                    (max 1.0d-6
                                         (if (getf relation :virtual-p)
                                             (or (selected-function-source-rows relation) 100.0d0)
                                             (select-scan-path-row-estimate table path)))))))))
      (setf paths (nreverse paths))
      (when (second paths)
        (let ((alternative (choose-index-join-alternative prepared paths)))
          (when alternative (setf (second paths) alternative))))
      paths)))

(defun select-plan-path-candidates (prepared &key outer-relations physical-only-p)
  "Cost scan paths and retain a sequential fallback for plan inspection."
  (when *cte-pull-planning-p*
    (return-from select-plan-path-candidates
      (values (loop repeat (length (getf prepared :relations))
                    collect (make-select-scan-path :kind :seq-scan)) nil)))
  (let* ((relations (getf prepared :relations))
         (table (getf prepared :table))
         (selected
           (cond
             ((null relations) nil)
             ((reorderable-inner-query-p relations (getf prepared :joins))
              (first (multiple-value-list
                      (choose-greedy-select-paths prepared))))
             ((and (null (getf prepared :joins))
                   (getf (first relations) :virtual-p))
              (list (make-select-scan-path :kind :seq-scan)))
             ((null (getf prepared :joins))
              (list (with-write-lock
                      (choose-select-scan-path table prepared :outer-relations outer-relations))))
             (t (choose-source-order-select-paths prepared))))
         (alternatives
           (unless physical-only-p
             (let ((seq-paths (loop repeat (length relations)
                                    collect (make-select-scan-path :kind :seq-scan))))
               (if (some (lambda (path) (member (select-scan-path-kind path) '(:index-scan :index-only-scan :bitmap-heap-scan))) selected)
                   (list selected seq-paths)
                   (list seq-paths))))))
    (values selected alternatives)))

(defun bitmap-input-plan (input)
  (let ((index (select-scan-path-index input)))
    (if index
        (list :bitmap-index-scan (pg-index-oid index) (pg-index-name index) (pg-index-method index))
        (cons (select-scan-path-kind input) (mapcar #'bitmap-input-plan (select-scan-path-key input))))))

(defun select-scan-plan-form (relation-index relation path physical-p)
  (let ((table (getf relation :table)))
    (cond
      ((getf relation :cte-worktable) (list :worktable-scan relation-index 0))
      ((getf relation :cte) (list :cte-scan relation-index 0))
      ((getf relation :subquery-plan)
       (list :subquery-scan relation-index (pg-class-oid table)
             (getf relation (if physical-p :subquery-physical :subquery-logical))))
      ((not physical-p) (list :scan relation-index (pg-class-oid table)))
      ((getf relation :partition-append))
      ((eq (select-scan-path-kind path) :bitmap-heap-scan)
       (list :bitmap-heap-scan relation-index (pg-class-oid table)
             (bitmap-input-plan (select-scan-path-key path))))
      ((member (select-scan-path-kind path) '(:index-scan :index-only-scan))
       (let ((range (select-scan-path-range path)))
         (list* (select-scan-path-kind path) relation-index (pg-class-oid table)
                (pg-index-oid (select-scan-path-index path))
                (select-scan-path-qual path) (select-scan-path-key path)
                (select-scan-path-parameter-expr path)
                (when range
                  (list (if (select-index-range-backward-p range) :backward :forward))))))
      (t (list :seq-scan relation-index (pg-class-oid table))))))

(defun local-join-operand (expression start end width)
  "Localize a checked integer expression without modifying the query. Reordered outer
rows already use query slots. Inner replay rows start at slot zero."
  (let ((copy (copy-tree expression)) (side nil))
    (some-local-plan-expression
     (lambda (node walk)
       (declare (ignore walk))
       (case (first node)
         (:col
          (let* ((slot (1- (second node)))
                 (input (if (<= start slot (1- end)) :inner :outer)))
            (unless (and (<= 0 slot (1- width)) (or (null side) (eq side input)))
              (return-from local-join-operand nil))
            (setf side input)
            (when (eq side :inner) (decf (second node) start))))
         ((:parameter :case-test) (return-from local-join-operand nil)))
       nil)
     copy)
    (when side
      (values copy side))))

(defun computed-hash-key-pair (join term)
  "Recognize a checked integer equality with one input per operand.
Keep expressions in local coordinates so replay can hash the same row
after a spill or a build-side reversal. Bare columns keep their slot."
  (when (and (eq (first term) :binop) (equal (second term) "=")
             (integer-row-comparison-p term))
    (multiple-value-bind (start end width) (join-input-slot-bounds join)
      (multiple-value-bind (a side) (local-join-operand (third term) start end width)
        (multiple-value-bind (b other) (local-join-operand (fourth term) start end width)
          (when (and a b (not (eq side other)))
            (when (eq side :inner) (rotatef a b))
            (flet ((key (operand)
                     (if (eq (first operand) :col) (1- (second operand)) operand)))
              (values (key a) (key b) (common-hash-join-key-type (expr-type a) (expr-type b))))))))))

(defun hash-join-key-slots (join &optional expressions-p)
  "Return hash keys and the ON condition left after the bucket equality checks.
MERGE consumes only slot numbers. SELECT can also bind integer expressions."
  (let ((width (getf join :left-width))
        (right-width (getf join :right-width))
        (left nil) (right nil) (types nil))
    (labels ((key-pair (qual)
               (multiple-value-bind (a b equality-p) (equality-column-references qual)
                 (cond (equality-p
                        (when (> (second a) (second b)) (rotatef a b))
                        (when (and (<= 1 (second a) width)
                                   (< width (second b) (1+ (+ width right-width))))
                          (values (1- (second a)) (- (second b) width 1)
                                  (common-hash-join-key-type (expr-type a) (expr-type b)))))
                       (expressions-p (computed-hash-key-pair join qual)))))
             (collect-key (qual)
               (multiple-value-bind (a b type) (key-pair qual)
                 (when type (push a left) (push b right) (push type types))))
             (residual (qual)
               (cond ((eq (first qual) :and)
                      (let ((a (residual (second qual)))
                            (b (residual (third qual))))
                        (cond ((null a) b)
                              ((null b) a)
                              (t (list* :and a b (cdddr qual))))))
                     ((collect-key qual) nil)
                     (t qual))))
      (let ((filter (residual (getf join :qual))))
        (when (and expressions-p filter (or (some #'consp left) (some #'consp right)))
          ;; An ON filter may guard arithmetic such as division by zero.
          ;; Preserve its evaluation order until it can run below the join.
          (return-from hash-join-key-slots (hash-join-key-slots join)))
        (when types
          (values (list (coerce (nreverse left) 'vector)
                        (coerce (nreverse right) 'vector)
                        (coerce (nreverse types) 'vector))
                  filter))))))

(defconstant +hash-join-entry-overhead-bytes+ 112)

(defun estimate-hash-build-bytes (table rows)
  "Estimate retained SQL row bytes without fetching or detoasting tuples."
  (let* ((statistics (pg-class-statistics table))
         (width (or (and statistics (pg-table-statistics-average-tuple-bytes statistics))
                    (ceiling (* +blcksz+ (table-page-estimate table)) (max 1 rows))))
         (toast (pg-class-toast table)))
    ;; Charge the hash entry, record and row-vector overhead, and one relation's
    ;; origin and presence. Heap and TOAST bytes approximate decoded values,
    ;; which can be larger for compressed or boxed data.
    (+ (* rows (+ width +hash-join-entry-overhead-bytes+ 64 64 16))
       (if toast (* +blcksz+ (buf-nblocks (pg-toast-relfilenode toast))) 0))))

(defun hash-join-streaming-limit (prepared)
  "Return an early row demand when no upper operator consumes all join rows."
  (let ((limit (getf prepared :limit)))
    (when (and (typep limit '(integer 0))
               (not (or (getf prepared :order) (getf prepared :where)
                        (getf prepared :aggregate-p) (getf prepared :distinct) (getf prepared :offset)
                        (getf prepared :has-having) (getf prepared :windows)
                        (getf prepared :set-functions))))
      limit)))

(defun hash-join-estimated-spill-pages (build-bytes left-bytes right-bytes preserve-probe-p)
  "Estimate sequential spill work when the retained build exceeds work_mem."
  (when (> build-bytes
           (hash-join-initial-build-memory (effective-query-work-memory-bytes) preserve-probe-p))
    (ceiling (+ left-bytes right-bytes) +blcksz+)))

(defconstant +hash-join-input-cpu-cost+ 0.02d0)

(defconstant +join-pair-cpu-cost+ 0.01d0)

(defun prefer-streaming-nested-loop-p (prepared join left right relations spill-pages left-rows right-rows)
  "Compare a lazy nested loop's first requested rows with spill startup.
Use a simple equality with statistics so the estimate has a match rate."
  (let* ((limit (and spill-pages (eq (getf join :type) :inner)
                     (hash-join-streaming-limit prepared)))
         ;; Composite keys estimate total matches, not how long a lazy
         ;; loop will scan before its first qualifying pair.
         (selectivity (and limit (eq (first (getf join :qual)) :binop)
                           (explain-equality-join-selectivity
                            join left right relations left-rows right-rows t))))
    (when (and selectivity (plusp selectivity))
      (let ((candidates (/ limit selectivity)))
        ;; Charge both full scans to both paths. The lazy loop can stop
        ;; inside its first materialization, before hashing or spill writes.
        (and (< candidates (* left-rows right-rows))
             (< (* 0.0225d0 candidates) (+ spill-pages (* +hash-join-input-cpu-cost+ (+ left-rows right-rows)))))))))

(defun hash-join-qual-reorderable-p (qual)
  "Allow stored calls only when execution uses the nonvolatile body pinned to the plan."
  (not
   (some-local-plan-expression
    (lambda (node walk)
      (declare (ignore walk))
      (case (first node)
        (:subplan t)
        (:func
         (let ((routine (getf (cdddr node) :portal-inline-routine)))
           (not (member (cond (routine (pg-routine-volatility routine))
                              ((not (getf (cdddr node) :routine-oid))
                               (analyzed-native-call-volatility node)))
                        '(:immutable :stable)))))))
    qual)))

(defun prefer-residual-hash-join-p (join keys left right relations left-rows right-rows)
  "Compare hash input work with the pairs eliminated before the ON filter.
Both plans scan the same inputs. Count only the saved pair cost, leaving
out any savings from evaluating expensive expressions less often. Require
statistics on every key so a default distinct count cannot drive the choice."
  (let ((fraction (explain-equality-join-selectivity
                   join left right relations left-rows right-rows t
                   (planner-equality-key-pairs join keys))))
    (and fraction
         (> (* +join-pair-cpu-cost+ left-rows right-rows (- 1.0d0 fraction))
            (* +hash-join-input-cpu-cost+ (+ left-rows right-rows))))))

(defvar *select-planning-depth* 0
  "Depth of PLAN-PREPARED-SELECT, including CTE bodies and set-operation arms.")

(defun local-hash-equality (local opposite types)
  "Recognize A = B AND A = f(C) in either order. Return the local test
and the index of the bare equality. Keep the key order for NULL handling."
  (when (and (integerp (aref opposite 0)) (eql (aref opposite 0) (aref opposite 1)))
    (let ((index (position-if #'integerp local)))
      (when (and index (consp (aref local (- 1 index))))
        (let ((column (list :col (1+ (aref local index)) :type (aref types index)))
              (expression (aref local (- 1 index))))
          (values (if (zerop index)
                      (list :binop "=" column expression :type :bool)
                      (list :binop "=" expression column :type :bool))
                  index))))))

(defun factor-hash-equality (keys)
  "Move an implied equality below a hash join and keep the bare key.
The planner admits computed keys only for unguarded inner joins. With
additional keys a NULL could skip evaluation of the selected expression."
  (destructuring-bind (left right types) keys
    (when (= (length types) 2)
      (flet ((keep-key (index)
               (mapcar (lambda (v) (vector (aref v index))) keys)))
        (multiple-value-bind (filter index) (local-hash-equality left right types)
          (when filter (return-from factor-hash-equality (values (keep-key index) filter nil))))
        (multiple-value-bind (filter index) (local-hash-equality right left types)
          (when filter (return-from factor-hash-equality (values (keep-key index) nil filter)))))))
  keys)

(defun implied-equality-rows (rows)
  "Use PostgreSQL's default equality selectivity for a same-input expression."
  (max 1 (round (* rows 0.005d0))))

(defun implied-equality-filter-p (node)
  (and (eq (first node) :filter) (eq (fourth node) :implied-equality)))

(defun allow-computed-hash-keys-p (prepared join)
  "Keep bounded startup and the nested loop's single-comparison COUNT shortcut.
Until input restrictions are pushed down, a parent filter can guard
arithmetic that would otherwise run while building the hash table."
  (and (eq (getf join :type) :inner) (not (getf prepared :limit)) (not (getf prepared :where))
       (not (getf prepared :has-having)) (= *select-planning-depth* 1)
       (not (getf join :qual-prefix-width)) (not (getf join :reordered))
       (not (and (eq (first (getf join :qual)) :binop)
                 (plusp (getf prepared :aggregate-count 0))
                 (not (getf prepared :group-keys)) (not (prepared-sorted-aggregate-p prepared))))))

(defun hash-input-scan-plan (index relation path filter)
  (let ((scan (select-scan-plan-form index relation path t)))
    (if filter (list :filter filter scan :implied-equality) scan)))

(defun select-two-table-hash-input (relations joins paths prepared)
  "Choose a two-way hash join when full scans make repeated probing costly."
  (let ((join (first joins)))
    (when (and (= (length relations) (length paths) 2) (null (rest joins))
               (member (getf join :type) '(:inner :left :right :full))
               (not (getf join :lateral-dependent))
               (every (lambda (relation)
                        (and (getf relation :table) (not (getf relation :virtual-p))
                             (not (getf relation :row-source))
                             (not (getf relation :lateral-dependent))))
                      relations)
               (every (lambda (path) (eq (select-scan-path-kind path) :seq-scan)) paths)
               (hash-join-qual-reorderable-p (getf join :qual)))
      (multiple-value-bind (keys residual) (hash-join-key-slots join (allow-computed-hash-keys-p prepared join))
        (when keys
          (with-write-lock
            (let ((left (getf (first relations) :table))
                  (right (getf (second relations) :table)))
              (ensure-current-table left)
              (ensure-current-table right)
              (let* ((left-rows (table-row-estimate left))
                     (right-rows (table-row-estimate right))
                     (large-p (> (* left-rows right-rows) (* 64 (+ left-rows right-rows)))))
                ;; A residual prevents the nested loop's direct equality shortcut.
                ;; Keep its low startup cost for bounded queries.
                (when (or large-p
                          (and residual (null (getf prepared :limit))
                               (pg-class-statistics left) (pg-class-statistics right)))
                  (multiple-value-bind (keys left-filter right-filter) (factor-hash-equality keys)
                    (let* ((left-input (if left-filter (implied-equality-rows left-rows) left-rows))
                           (right-input (if right-filter (implied-equality-rows right-rows) right-rows))
                           ;; An empty build suppresses arithmetic on the probe side.
                           ;; Choose the direction before applying implied selectivity.
                           (left-size (or (select-scan-path-hash-build-bytes (second paths))
                                          (estimate-hash-build-bytes left left-rows)))
                           (right-size (estimate-hash-build-bytes right right-rows))
                           (build-left-p (< left-size right-size))
                           (left-bytes (if left-filter (estimate-hash-build-bytes left left-input) left-size))
                           (right-bytes (if right-filter (estimate-hash-build-bytes right right-input) right-size))
                           (build-bytes (if build-left-p left-bytes right-bytes))
                           (preserve-probe-p (member (getf join :type)
                                                     (if build-left-p '(:right :full) '(:left :full))))
                           (spill-pages (hash-join-estimated-spill-pages build-bytes
                                                                         left-bytes right-bytes preserve-probe-p))
                           (left-node (hash-input-scan-plan 0 (first relations) (first paths) left-filter))
                           (right-node (hash-input-scan-plan 1 (second relations) (second paths) right-filter)))
                      (when (if large-p
                                (not (prefer-streaming-nested-loop-p prepared join left-node right-node relations
                                                                     spill-pages left-rows right-rows))
                                (and (null spill-pages)
                                     (prefer-residual-hash-join-p join keys left-node right-node relations
                                                                  left-rows right-rows)))
                        (list :hash-join (list* :hash-keys keys :hash-residual residual
                                                :build-left-p build-left-p
                                                :estimated-build-bytes build-bytes
                                                :estimated-build-rows (if build-left-p left-input right-input)
                                                :hash-spill-pages spill-pages join)
                              left-node right-node)))))))))))))

(defun select-unreordered-input (relations joins paths physical-p)
  "Build independently right-preserving comma items before taking their product."
  (let ((tag (if physical-p :nested-loop-join :join))
        (pending joins)
        (index 0))
    (labels ((scan ()
               (let ((i (prog1 index (incf index))))
                 (select-scan-plan-form
                  i (nth i relations)
                  (or (nth i paths)
                      (make-select-scan-path :kind :seq-scan))
                  physical-p))))
      (let ((input (scan)))
        (loop while pending
              for join = (pop pending)
              for item = (right-preserving-from-item-tail join pending)
              do (if item
                     (let* ((prefix (getf join :left-width))
                            (width (getf join :right-width))
                            (dependent-p (some (lambda (part) (getf part :lateral-dependent))
                                               (cons join item)))
                            (right (scan)))
                       (dolist (part item)
                         (pop pending)
                         (let ((local (copy-list part)))
                           (setf (getf local :left-width) width
                                 (getf local :qual-prefix-width) prefix
                                 right (list tag local right (scan)))
                           ;; Analyzer legality rules ensure that a right-preserving RHS
                           ;; can only refer to the fixed prefix, so it never rescans per local-left row.
                           (when (member (getf local :type) '(:right :full))
                             (setf (getf local :lateral-dependent) nil))
                           (incf width (getf local :right-width))))
                       (let ((cross (copy-list join)))
                         (setf (getf cross :right-width) width
                               (getf cross :lateral-dependent) dependent-p
                               (getf cross :from-item-boundary) t
                               input (list tag cross input right))))
                     (setf input (list tag join input (scan)))))
        input))))

(defun select-plan-input-form (prepared physical-p paths)
  (let* ((relations (getf prepared :relations))
         (joins (getf prepared :joins))
         (join-order (getf prepared :join-order))
         (hash-input (when physical-p (select-two-table-hash-input relations joins paths prepared))))
    (when hash-input (return-from select-plan-input-form hash-input))
    (when (and physical-p (second paths) (select-scan-path-merge (second paths)))
      (let* ((spec (select-scan-path-merge (second paths)))
             (slot (1+ (getf spec :left-slot)))
             (order (list (list (list :sort-output slot)))))
        (return-from select-plan-input-form
          (list :merge-join (append spec (first joins))
                (list :sort order (select-scan-plan-form 0 (first relations) (first paths) t) :merge-input
                      (getf spec :preserved-rows))
                (select-scan-plan-form 1 (second relations) (second paths) t)))))
    (if (null relations)
        '(:result)
        (if join-order
            (let ((input nil)
                  (left-width 0))
              (dolist (relation-index join-order)
                (let* ((relation (nth relation-index relations))
                       (path (or (nth relation-index paths)
                                 (make-select-scan-path :kind :seq-scan)))
                       (right (select-scan-plan-form
                               relation-index relation path physical-p)))
                  (if input
                      (let ((join (list :type :inner :qual '(:bool t)
                                        :left-width left-width
                                        :right-width (getf relation :width)
                                        :right-offset (getf relation :offset)
                                        :reordered t)))
                        (setf input
                              (list (if physical-p :nested-loop-join :join)
                                    join input right)))
                      (setf input right))
                  (incf left-width (getf relation :width))))
              input)
            (select-unreordered-input relations joins paths physical-p)))))

(defun select-reordered-join-qual (prepared)
  (let ((quals (remove '(:bool t) (mapcar (lambda (join) (getf join :qual))
                                          (getf prepared :joins))
                       :test #'equal)))
    (when quals
      (reduce (lambda (left right)
                (list :and left right :type :bool :typmod -1))
              (rest quals) :initial-value (first quals)))))

(defun prepared-sorted-aggregate-p (prepared)
  "Choose sorted aggregation for non-count transitions or record group keys.
Anonymous records lack hash support in C. Adjacent SQL equality also permits a
record comparison to stop before an unsupported later field."
  (or (some (lambda (descriptor)
              (or (getf descriptor :aggregate-filter)
                  (not (eq (getf descriptor :kind) :count))))
            (getf prepared :aggregates))
      (some (lambda (key) (eq (expr-type key) :record))
            (getf prepared :group-keys))))

(defun select-distinct-plan-kind (prepared physical-p)
  "Choose the DISTINCT implementation for the projected keys.
Anonymous records lack hash support in C. For ordered DISTINCT with an
indeterminate key, use PostgreSQL's sort path so comparison support checks
the collation before the first input row."
  (cond ((not physical-p) :distinct)
        ((some (lambda (target)
                 (let* ((key (getf target :expr))
                        (type (expr-type key)))
                   (or (eq type :record)
                       (and (getf prepared :order)
                            (plusp (sql-type-collation-oid type))
                            (zerop (expr-collation key))))))
               (getf prepared :targets))
         :sorted-distinct)
        (t :hash-distinct)))

(defun constant-distinct-record-p (expression prepared)
  "Prove that a DISTINCT record key is constant through supported projections.
This is a bounded proof, not a general constant-expression test. Follow column
aliases only through pullable subqueries and unshared CTEs, and accept a whole
row only when its source has no relations and every target is a literal,
parameter, or cast thereof. Stop at query fences, volatile targets, lateral or
worktable sources, and potentially null-extending joins. For aggregate output,
first translate the output slot to its group key. Failure to prove constancy
returns NIL and leaves the key in DISTINCT.

The window constant predicate is insufficient here: it does not follow source
lineage or recognize parameters. The pull-up fences follow the relevant cases
of C's is_simple_subquery, rather than claiming a complete equivalent."
  (labels ((constant-p (form)
             (case (first form)
               ((:const :bool :parameter) t)
               (:cast (constant-p (second form)))
               (otherwise nil)))
           (nonnullable-p (query)
             (every (lambda (join) (member (getf join :type) '(:inner :cross)))
                    (getf query :joins)))
           (pullable-p (query)
             ;; Match the relevant fences in C is_simple_subquery.
             (and query
                  (notany (lambda (target) (cte-expression-volatile-p (getf target :expr)))
                          (getf query :targets))
                  (notany (lambda (key) (getf query key))
                          '(:set-operation :aggregate-p :group-keys :has-having
                            :set-functions :windows :order :limit :distinct :ctes))))
           (source-query (source)
             (unless (or (getf source :lateral-dependent)
                         (getf source :cte-worktable))
               (or (getf source :subquery-prepared)
                   (let ((cte (getf source :cte)))
                     (when (and cte (not (sql-cte-shared-p cte)))
                       (sql-cte-prepared cte))))))
           (record-constant-p (form query)
             (when (nonnullable-p query)
               (let ((sources (or (getf query :source-relations)
                                  (getf query :relations))))
                 (case (first form)
                   (:whole-row
                    (let* ((source (nth (getf (cdddr form) :source-index) sources))
                           (child (source-query source)))
                      (and (pullable-p child) (not (getf child :relations))
                           (every (lambda (target) (constant-p (getf target :expr)))
                                  (getf child :targets)))))
                   (:col
                    (let* ((slot (1- (second form)))
                           (source (find-if
                                    (lambda (source)
                                      (<= (getf source :offset) slot
                                          (1- (+ (getf source :offset)
                                                 (getf source :width)))))
                                    sources))
                           (child (and source (source-query source))))
                      (and (pullable-p child)
                           (record-constant-p
                            (getf (nth (- slot (getf source :offset))
                                       (getf child :targets)) :expr)
                            child)))))))))
    (and (eq (expr-type expression) :record)
         (let ((source-expression
                 (if (getf prepared :aggregate-p)
                     ;; Translate the grouped output slot once to its source key.
                     (when (eq (first expression) :col)
                       (nth (1- (second expression)) (getf prepared :group-keys)))
                     expression)))
           (and source-expression (record-constant-p source-expression prepared))))))

(defun select-distinct-keys (prepared)
  "Build the keys for DISTINCT, placing ORDER BY keys first for sorted plans.
Remove duplicate target positions and prune proven constant record keys before
sorting and adjacent equality. The remaining key order controls sort priority."
  (let* ((targets (getf prepared :targets))
         (sorted-p (eq (select-distinct-plan-kind prepared t) :sorted-distinct))
         (keys (remove-duplicates
                (append (when sorted-p (mapcar #'car (getf prepared :order)))
                        (loop for target in targets for position from 1
                              collect (projected-target-ref target position)))
                :key #'second :test #'eql :from-end t)))
    (if sorted-p
        (remove-if (lambda (key)
                     (constant-distinct-record-p
                      (getf (nth (1- (second key)) targets) :expr) prepared))
                   keys)
        keys)))

(defun join-input-slot-bounds (join)
  "Return the right input's half-open slot interval and combined row width."
  (let* ((left (getf join :left-width))
         (right (getf join :right-width))
         (start (if (getf join :reordered) (getf join :right-offset) left)))
    (values start (+ start right) (+ left right))))

(defun join-column-offsets (join a b)
  "Return outer and inner slots and whether A is the inner column."
  (multiple-value-bind (start end width) (join-input-slot-bounds join)
    (let ((a (1- (second a))) (b (1- (second b))))
      (when (and (<= 0 a) (< a width) (<= 0 b) (< b width))
        (cond
          ((and (not (<= start a (1- end))) (<= start b (1- end)))
           (cons a (- b start)))
          ((and (not (<= start b (1- end))) (<= start a (1- end)))
           (values (cons b (- a start)) t)))))))

(defun equality-join-key-offsets (join qual compatible-types-p)
  "Return the two input offsets for a bare column equality with compatible types."
  (declare (dynamic-extent compatible-types-p))
  (multiple-value-bind (a b equality-p) (equality-column-references qual)
    (when (and equality-p (not (getf join :qual-prefix-width))
               (funcall compatible-types-p (expr-type a) (expr-type b)))
      (values (join-column-offsets join a b)))))

(defun integer-join-key-offsets (join qual)
  "Recognize signed integer equality for executor paths that require integer keys."
  (equality-join-key-offsets join qual
                             (lambda (left right)
                               (and (member left '(:int2 :int4 :int8))
                                    (member right '(:int2 :int4 :int8))))))

(defun build-select-plan-tree (prepared physical-p paths)
  (let* ((input (select-plan-input-form prepared physical-p paths))
         (window-junk nil)
         (where (getf prepared :where))
         (aggregate-p (getf prepared :aggregate-p))
         (degenerate-having-p (and (getf prepared :has-having)
                                   (not (getf prepared :group-keys))
                                   (zerop (getf prepared :aggregate-count 0)))))
    (when (and (getf prepared :join-order) (not (eq (first input) :hash-join)))
      (let ((join-qual (select-reordered-join-qual prepared)))
        (when join-qual
          ;; A false or NULL constant rejects every joined row. Keep the filter
          ;; on a Result input so scans removed by this test are not initialized.
          (when (and (window-constant-expression-p join-qual)
                     (not (true-p (eval-expr join-qual #()))))
            (setf input '(:result)))
          (if (and physical-p
                   (= (length (getf prepared :join-order)) 2)
                   (eq (first input) :nested-loop-join)
                   (integer-row-comparison-p join-qual))
              ;; Both inputs have their final slots here even after reordering.
              ;; Reject failed pairs before returning a row to the parent.
              (setf (getf (second input) :qual) join-qual)
              (setf input (list :filter join-qual input))))))
    (when degenerate-having-p
      ;; With no transitions or grouping keys, HAVING alone generates one row;
      ;; neither the FROM input nor its WHERE clause can change that group.
      (setf input '(:result) where nil))
    (when (and where (eq (first input) :index-scan) (null (rest paths)))
      (let* ((conjuncts (where-conjuncts where))
             (residual (partial-index-residual-conjuncts (first paths) conjuncts)))
        (unless (eq residual conjuncts)
          (setf where (when residual
                        (reduce (lambda (left right) (list :and left right :type :bool :typmod -1))
                                residual))))))
    (when where
      (when (and (window-constant-expression-p where) (not (true-p (eval-expr where #()))))
        (setf input '(:result)))
      (setf input (list :filter where input)))
    (when aggregate-p
      (setf input
            (list (if physical-p
                      (if (prepared-sorted-aggregate-p prepared) :sorted-aggregate :hash-aggregate)
                      :aggregate)
                  (getf prepared :group-keys)
                  (if (prepared-sorted-aggregate-p prepared)
                      (getf prepared :aggregates) (getf prepared :aggregate-count))
                  input)))
    (when (getf prepared :having)
      (setf input (list :filter (getf prepared :having) input)))
    ;; Project shared keys after grouping; window stages append their slots before
    ;; set-returning expressions and final target projection.
    (when (getf prepared :window-keys)
      (let ((keys (getf prepared :window-keys))
            (inactive (and *cte-retain-window-junk-p* (getf prepared :windows)
                           (getf prepared :window-unused-key-indices))))
        ;; Preserve analyzed slot numbers. A shared producer still evaluates
        ;; its hidden outputs, but only after projecting the visible targets.
        (when inactive
          (setf keys
                (loop for key in keys for i from 0
                      collect (if (member i inactive)
                                  (progn
                                    (push key window-junk)
                                    (list :const +null+ :type (expr-type key)
                                          :typmod (expr-typmod key)))
                                  key))))
        (setf input (list :window-input keys input))))
    (dolist (stage (window-plan-stages prepared))
      ;; The projection reserves every result slot. Nonterminal WindowAgg
      ;; stages also return private, full-width rows, even after replay.
      (when (eq (first input) :window-input)
        (nconc input (list (getf stage :width))))
      (when (member (first input) '(:window-input :window))
        (setf (getf stage :private-input-p) t))
      (setf input (list :window stage input)))
    ;; Record the pre-ProjectSet width, including window slots. The resumable
    ;; sort path uses it to distinguish source columns from generated values.
    (when (getf prepared :set-functions)
      (setf input (list :project-set (getf prepared :set-functions) input
                        (when (getf prepared :window-input-width)
                          (+ (getf prepared :window-input-width)
                             (length (getf prepared :windows)))))))
    (setf input (list :project (getf prepared :targets) input))
    (when window-junk
      ;; Store hidden expressions in the fourth :project slot or fifth
      ;; :project-set slot. A projection evaluates them per emitted row.
      ;; Bare sets evaluate them per expansion attempt, including the last.
      ;; A sort below expansion evaluates them once per input before sorting.
      (let ((projection (or (project-set-projection-node input (getf prepared :order)) input)))
        (nconc projection (list (nreverse window-junk)))))
    (when (and (getf prepared :distinct) (not (getf prepared :distinct-on-indices)))
      (setf input (list (select-distinct-plan-kind prepared physical-p)
                        (select-distinct-keys prepared)
                        input)))
    (finish-select-plan-tree
     input prepared physical-p
     (and physical-p (not aggregate-p) (null (rest paths))
          (let ((range (and (first paths) (select-scan-path-range (first paths)))))
            (and range (select-index-range-ordered-p range)))))))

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

(defun rebase-select-plan-tree (tree offset)
  "Copy nested SELECT IR, rebasing relation handles but keeping local Var slots."
  (let ((copy (copy-tree tree)))
    (map-query-plan-nodes
     (lambda (node)
       (when (query-plan-relation-node-p node)
         (incf (second node) offset)))
     copy)
    copy))

(defun flatten-select-subplans (prepared)
  "Splice child trees into a single registration and index-lease domain."
  (let ((relations (expand-partition-scans prepared)))
    (dolist (relation (getf prepared :relations))
      (let ((child (getf relation :subquery-plan)))
        (when child
          (let ((offset (length relations)))
            (setf (getf relation :subquery-logical)
                  (rebase-select-plan-tree (query-plan-logical child) offset)
                  (getf relation :subquery-physical)
                  (rebase-select-plan-tree (query-plan-physical child) offset))
            (setf relations
                  (append relations (getf (query-plan-prepared child) :relations)))))))
    (append relations (expression-subquery-relations prepared))))

(defun plan-select-query (ast)
  "Prepare nested SELECTs together, then choose paths without holding the catalog mutex."
  (plan-prepared-select (prepare-select ast)))
