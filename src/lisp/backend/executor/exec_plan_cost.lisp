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

(defun explain-column-groups (table column rows)
  "Count analyzed values including the NULL group, capped by the input."
  (let ((statistics (when table (table-statistics-column table column))))
    (when statistics
      (max 1 (min rows (+ (pg-column-statistics-distinct-count statistics)
                          (if (plusp (pg-column-statistics-null-fraction statistics)) 1 0)))))))

(defun join-key-endpoints (table column)
  "Include common values outside the sampled histogram, as in mergejoinscansel.
The histogram stores scalar bounds but common values retain their SQL types."
  (let* ((stats (table-statistics-column table column))
         (bounds (and stats (pg-column-statistics-histogram-bounds stats))))
    (when bounds
      (let ((low (first bounds)) (high (car (last bounds))))
        (dolist (entry (pg-column-statistics-most-common-values stats))
          (let ((key (planner-range-scalar (car entry))))
            (setf low (min low key) high (max high key))))
        (values low high)))))

(defun merge-index-scan-fraction (left column right attnum type)
  "Estimate how much of the forward index reaches the largest preserved key."
  (let ((maximum (nth-value 1 (join-key-endpoints left column))))
    (when maximum
      (planner-scalar-range-selectivity right attnum "<=" maximum type))))

(defun cost-index-merge-path (left right probe column attnum fraction)
  "Compare sorted preserved rows and one forward scan with repeated descents.
Charge sort spill and duplicate replay. Give the loop credit for repeated
keys as though it could retain every completed result."
  (let* ((index (select-scan-path-index probe))
         (rows (table-row-estimate left))
         (inner (table-row-estimate right))
         (groups (explain-column-groups left column rows))
         (distinct (explain-column-groups right attnum inner))
         (pages (max 1 (planner-relation-pages (pg-index-relfilenode index))))
         (selectivity (select-scan-path-selectivity probe))
         (ordered (make-select-scan-path :kind :index-scan :index index :selectivity 1.0d0
                                         :range (make-select-index-range :ordered-p t :equality-count 0
                                                                         :lower (make-btree-scan-bound
                                                                                 :prefix (encode-index-key (list +null+) (index-types index right))
                                                                                 :inclusive-p nil)))))
    (when (and groups distinct (plusp inner) (plusp rows))
      (multiple-value-bind (cost ignored startup) (select-scan-path-cost right ordered)
        (declare (ignore ignored))
        (let* ((scan (+ startup (* fraction (+ (- cost startup) pages (* 0.005d0 inner)))))
               (sort (nth-value 2 (explain-sort-cost 0.0d0 rows rows left)))
               (matches (/ (* rows inner) (max groups distinct)))
               (output (max rows matches))
               (replay (* 0.01d0 (- rows groups)))
               (merge (+ sort scan replay (* 0.0025d0 (+ rows (* fraction inner) (max 0 (- matches rows))))
                         (* 0.01d0 output)))
               (probes (repeated-index-scan-cost inner (table-page-estimate right) pages
                                                 (max 1 (ceiling (log pages 100)))
                                                 selectivity (* inner selectivity) groups))
               (loop-cost (+ (* groups probes) (* 0.0125d0 output))))
          ;; In cache, ordered scans still decode and check heap rows
          ;; skipped between keys. Charge a tuple for each repeated
          ;; preserved row copied to replay storage. Compare both
          ;; with the binary searches saved per distinct probe.
          (when (and (< merge loop-cost)
                     (< (+ replay (* 0.0175d0 (max 0 (- (* fraction inner) (* groups inner selectivity)))))
                        (* 0.0025d0 groups (ceiling (log (max 2 inner) 2d0)))))
            (setf (select-scan-path-merge ordered)
                  (list :left-slot (1- column) :right-slot (1- attnum)
                        :preserved-rows (ceiling rows) :rows (round output) :run-cost (- merge sort startup)))
            ordered))))))

(defun resident-key-build-bytes (left rows type limit)
  "Price the executor's initial table including alignment for boxed keys.
Reject estimates requiring another batch or more rows than array slots."
  (when (>= limit 8192)
    (if (> (* rows (hash-join-row-charge #() nil nil)) limit)
        (multiple-value-bind (size buckets charge) (compact-hash-layout limit rows)
          (declare (ignore buckets))
          (let ((bytes (+ charge (* rows (case type ((:int8 :uuid) 32) (otherwise 0))))))
            (when (and (< rows size) (<= bytes limit)) bytes)))
        (let ((bytes (estimate-hash-build-bytes left rows)))
          (when (<= bytes limit) bytes)))))

(defun index-probe-overlap (left right attnum)
  "Discount probes beyond the sampled index endpoints. Such misses can
reuse the boundary leaf and require no heap fetch. Without a scalar
histogram use the full probe count."
  (multiple-value-bind (low high) (join-key-endpoints right attnum)
    (if low
        (let ((type (pg-column-type (aref (pg-class-columns right) (1- attnum)))))
          (max 0d0 (- (planner-scalar-range-selectivity left 1 "<=" high type)
                      (planner-scalar-range-selectivity left 1 "<" low type))))
        1d0)))

(defun resident-key-hash-path (left right type attnum)
  "Compare a resident build with repeated parameterized B-tree lookups.
Even ordered probes pay descent CPU on cached pages. As in btcostestimate,
charge each estimated overlapping search, including the second before
direct memo admission.
The second value discounts correlated work only when deciding whether
to bypass the ordered merge alternative for UUIDs."
  (let* ((rows (table-row-estimate left))
         (inner (table-row-estimate right))
         (groups (explain-column-groups left 1 rows))
         (stats (table-statistics-column left 1))
         (corr (and stats (pg-column-statistics-correlation stats)))
         (limit (hash-join-initial-build-memory (effective-query-work-memory-bytes) nil)))
    (when (and groups corr (< rows inner) (> (* rows inner) (* 64 (+ rows inner)))
               (not *datum-origin-capture*)
               (every (lambda (col) (member (pg-column-type col) '(:int2 :int4 :int8 :uuid)))
                      (pg-class-columns right)))
      (let* ((probes (* (index-probe-overlap left right attnum) (min rows (* groups 2))))
             (lookup (* probes (+ 0.015d0 (index-descent-cpu-cost inner 1))))
             ;; One tuple plus a hash operation per build row. The fixed
             ;; probe scan checks the hash and bucket before decoding hits.
             (hash-cost (+ (* 0.0125d0 rows) (* 0.015d0 inner))))
        (when (> lookup hash-cost)
          (let ((bytes (resident-key-build-bytes left rows type limit)))
            (when bytes
              (values (make-select-scan-path :kind :seq-scan :hash-build-bytes bytes)
                      (> (* lookup (- 1d0 (* corr corr))) hash-cost)))))))))

(defun choose-index-join-alternative (prepared paths)
  "Consider a simple LEFT equality with an existing parameterized B-tree.
A partial result may prefer cheap startup. Keep that choice for bounded queries."
  (let* ((relations (getf prepared :relations))
         (joins (getf prepared :joins))
         (join (first joins))
         (probe (second paths))
         (index (and probe (select-scan-path-index probe)))
         (outer (and index (select-scan-path-parameter-expr probe))))
    (when (and outer (= (length relations) 2) (= (length joins) 1)
               (eq (getf join :type) :left) (not (getf join :lateral-dependent))
               (eq (first (third (getf join :qual))) :col)
               (eq (first (fourth (getf join :qual))) :col)
               (not (pg-index-predicate index))
               (eq (select-scan-path-kind (first paths)) :seq-scan)
               (not (or (getf prepared :limit) (getf prepared :offset) (getf prepared :where)))
               (every (lambda (r) (and (getf r :table) (not (getf r :virtual-p))
                                       (not (getf r :row-source)))) relations))
      (let* ((left (getf (first relations) :table))
             (right (getf (second relations) :table))
             (column (second outer))
             (attnum (first (pg-index-columns index)))
             (type (expr-type outer))
             (right-type (first (index-types index right))))
        (flet ((hash-path ()
                 (when (and (= 1 (length (pg-class-columns left)))
                            (member type '(:int2 :int4 :int8 :uuid))
                            (common-hash-join-key-type type right-type))
                   (resident-key-hash-path left right type attnum)))
               (merge-path ()
                 (when (and (member type '(:int2 :int4 :int8 :date :time :timestamp :timestamptz :uuid))
                            (planner-scalar-range-types-compatible-p right-type type)
                            (not (eq right-type :numeric)))
                   (let ((fraction (merge-index-scan-fraction left column right attnum type)))
                     (when fraction
                       (cost-index-merge-path left right probe column attnum fraction))))))
          ;; Sorting scattered UUIDs requires full-width comparisons. Give
          ;; a resident build first refusal when correlation favors hashing.
          (if (eq type :uuid)
              (multiple-value-bind (hash bypass-merge-p) (hash-path)
                (if bypass-merge-p hash (or (merge-path) hash)))
              (or (merge-path) (hash-path))))))))

(defun explain-window-group-size (table keys rows)
  "Estimate rows per group from component columns as in estimate_num_groups.
Count shared columns once, including across partition and peer keys since
a partition key cannot distinguish peers within its own partition."
  (let ((columns nil) (groups 1))
    (dolist (key (remove-duplicates keys :test #'equal))
      (let ((input (window-input-expression key)) (variable-p nil))
        (cond
          ((eq (expr-type input) :bool) (setf groups (min rows (* groups 2))))
          (t
           (some-local-plan-expression
            (lambda (node walk)
              (declare (ignore walk))
              (case (first node)
                (:col (setf variable-p t) (pushnew (second node) columns))
                ((:outer-ref :subplan) (return-from explain-window-group-size nil)))
              nil)
            input)
           (when (and (not variable-p) (analyzed-expression-volatile-p input))
             (return-from explain-window-group-size 1))))))
    (dolist (column columns)
      ;; DEFAULT_NUM_DISTINCT in utils/selfuncs.h.
      (setf groups (min rows (* groups (or (explain-column-groups table column rows) 200)))))
    (/ rows groups)))

(defun strict-integer-operator (input)
  "Recognize strict integer arithmetic without running SQL at plan time."
  (when (and (eq (first input) :binop)
             (member (expr-type input) '(:int2 :int4 :int8))
             (member (expr-type (third input)) '(:int2 :int4 :int8))
             (member (expr-type (fourth input)) '(:int2 :int4 :int8)))
    (sql-integer-arithmetic-operator (second input))))

(defun window-input-null-fraction (table expression)
  "Propagate NULLs through strict integer operations. Marginal statistics
cannot tell how often two distinct nullable columns are NULL together."
  (let ((nullable-column nil)
        (fraction 0.0d0))
    (labels ((visit (input)
               (case (first input)
                 (:const (when (eq (second input) +null+) (setf fraction 1.0d0)) t)
                 (:col
                  (let* ((column (second input))
                         (stats (when table (table-statistics-column table column)))
                         (rate (when stats (pg-column-statistics-null-fraction stats))))
                    (and rate
                         (or (zerop rate) (eql column nullable-column)
                             (unless nullable-column
                               (setf nullable-column column fraction (max fraction rate)))))))
                 (:binop (and (strict-integer-operator input)
                              (visit (third input)) (visit (fourth input)))))))
      (when (visit (window-input-expression expression)) fraction))))

(defun window-remainder-bucket-demand (low high divisor lag-p size demand)
  "Mean startup rows for a uniform integer bucket with a constant modulus.
Endpoint interpolation misses wraps. Sum whole periods and at most two
partial periods without visiting each value. The forward demand above one
row grows linearly at the non-NULL search rate until the partition ends."
  (when lag-p (psetf low (- high) high (- low)))
  ;; SQL remainder has the dividend's sign. Backward targets cost one row.
  (when (or (not (plusp high)) (= 1 (abs divisor)) (<= size 1))
    (return-from window-remainder-bucket-demand 1))
  (let* ((period (abs divisor))
         (cap (1- size))
         (step (1- (funcall demand (if lag-p -1 1))))
         (stop (1+ (floor cap step))))
    (flet ((extra (start end)
             ;; Sum the increasing and saturated parts of [START,END).
             (let* ((split (max start (min end stop)))
                    (sum (ash (* (- split start) (+ start split -1)) -1)))
               (+ (* step sum) (* cap (- end split))))))
      (multiple-value-bind (start-cycle start) (floor (max 0 low) period)
        (multiple-value-bind (end-cycle end) (floor (1+ high) period)
          (let ((cycles (- end-cycle start-cycle)))
            (1+ (/ (if (zerop cycles)
                       (extra start end)
                       (+ (extra start period) (* (1- cycles) (extra 0 period)) (extra 0 end)))
                   (1+ (- high low))))))))))

(defun window-offset-mean-demand (stats demand &optional bucket-demand)
  "Estimate rows needed for a relative lookup with a column offset.
Range selectivity alone loses the distance to each target. Weight
common values directly and approximate each remaining equidepth bucket
by its endpoints unless BUCKET-DEMAND integrates the interior. A NULL offset needs only the current row."
  (let* ((mass (pg-column-statistics-null-fraction stats))
         (mean mass)
         (bounds (pg-column-statistics-histogram-bounds stats)))
    (dolist (entry (pg-column-statistics-most-common-values stats))
      (incf mass (cdr entry))
      (incf mean (* (cdr entry) (funcall demand (car entry)))))
    ;; Allow for roundoff when the common values cover the entire sample.
    (cond ((>= mass (- 1.0d0 1.0d-12)) mean)
          ((rest bounds)
           (let* ((low (first bounds))
                  (previous (unless bucket-demand (funcall demand low)))
                  (sum 0.0d0))
             (dolist (bound (rest bounds))
               (if bucket-demand
                   (incf sum (funcall bucket-demand low bound))
                   (let ((next (funcall demand bound)))
                     (incf sum (/ (+ previous next) 2))
                     (setf previous next)))
               (setf low bound))
             (+ mean (* (- 1.0d0 mass) (/ sum (1- (length bounds))))))))))

(defun window-relative-mean-demand (table expression demand lag-p size)
  "Estimate relative offsets without evaluating SQL or raising sample errors.
Use one draw for a repeated column and independent marginal distributions
for distinct columns. Division needs a known nonzero denominator. For remainder
histograms sum the wrapped forward distances inside each bucket."
  (unless table (return-from window-relative-mean-demand nil))
  (let* ((input (window-input-expression expression))
         (operator (and (eq (expr-type input) :int4) (strict-integer-operator input))))
    (flet ((statistics (arg)
             (when (eq (first arg) :col)
               (table-statistics-column table (second arg))))
           (combine (left right)
             (let ((offset (funcall operator left right)))
               (unless (<= +int4-min+ offset +int4-max+)
                 (return-from window-relative-mean-demand nil))
               (funcall demand offset))))
      (when (eq (first input) :col)
        (let ((stats (statistics input)))
          (return-from window-relative-mean-demand
            (when stats (window-offset-mean-demand stats demand)))))
      (unless operator (return-from window-relative-mean-demand nil))
      (let* ((left (third input))
             (right (fourth input))
             (op (second input))
             (lhs (statistics left))
             (rhs (statistics right)))
        (when (member op '("/" "%") :test #'string=)
          (unless (and lhs (eq (first right) :const) (integerp (second right))
                       (not (zerop (second right))))
            (return-from window-relative-mean-demand nil)))
        (flet ((paired (x)
                 (flet ((given-right (y) (combine x y)))
                   (declare (dynamic-extent #'given-right))
                   (or (window-offset-mean-demand rhs #'given-right)
                       (return-from window-relative-mean-demand nil))))
               (repeated (x) (combine x x))
               (fixed-right (x) (combine x (second right)))
               (remainder-bucket (low high)
                 (window-remainder-bucket-demand low high (second right) lag-p size demand))
               (fixed-left (y) (combine (second left) y)))
          (declare (dynamic-extent #'paired #'repeated #'remainder-bucket #'fixed-left #'fixed-right))
          (cond ((and lhs rhs)
                 (window-offset-mean-demand lhs (if (eql (second left) (second right)) #'repeated #'paired)))
                ((and lhs (eq (first right) :const) (integerp (second right)))
                 (window-offset-mean-demand lhs #'fixed-right (when (string= op "%") #'remainder-bucket)))
                ((and rhs (eq (first left) :const) (integerp (second left)))
                 (window-offset-mean-demand rhs #'fixed-left))))))))

(defun window-lookup-startup-rows (function table rows frame order partition)
  "Estimate first-row demand before the partition and peer caps.
Relative lookups start after the current row. Frame searches include it.
For IGNORE NULLS assume independent draws at the analyzed density.
An empty sample of non-NULLs predicts exhaustion, capped by the caller."
  (let* ((kind (getf function :kind))
         (args (getf function :input))
         (skip (eq (getf function :null-treatment) :ignore))
         (null-rate (when skip (window-input-null-fraction table (first args)))))
    (flet ((search-rows (n &optional current-row-end)
             (unless skip (return-from search-rows n))
             ;; Only the first row is eligible. A second probe tests
             ;; frame membership if the first row cannot satisfy N.
             (when (and current-row-end (> n 1)) (return-from search-rows 2))
             (unless null-rate (return-from window-lookup-startup-rows nil))
             (when current-row-end
               (return-from search-rows (1+ null-rate)))
             (let ((density (- 1.0d0 null-rate)))
               (if (plusp density) (/ n density) rows))))
      (ecase kind
        ((:lead :lag)
         (let ((back (fixed-window-lookback function)))
           (if back
               (if (minusp back) (1+ (search-rows (- back))) 1)
               (let ((size (explain-window-group-size table partition rows)))
                 (when size
                   (flet ((demand (offset)
                            (let ((forward (if (eq kind :lead) offset (- offset))))
                              (if (plusp forward) (min size (1+ (search-rows forward))) 1))))
                     (declare (dynamic-extent #'demand))
                     (window-relative-mean-demand table (second args) #'demand (eq kind :lag) size)))))))
        (:last-value 1)
        ((:first-value :nth-value)
         (let ((n (if (eq kind :first-value) 1
                      (when (eq (first (second args)) :const) (second (second args))))))
           (when (and (integerp n) (plusp n))
             ;; IGNORE NULLS tests membership at every step. The peer
             ;; reader already fetches the first row outside the group.
             (cond ((and skip (eq (second frame) :current) (eq (first frame) :rows))
                    (search-rows n t))
                   ((and skip (eq (second frame) :current) order) 1)
                   (t (search-rows n))))))))))

(defun window-range-lookup-startup-rows (functions table rows frame order partition)
  "Estimate the first pull of a lazy RANGE partition.
Follow get_windowclause_startup_tuples for integer steps and use
DEFAULT_INEQ_SEL for unknown FOLLOWING distances. Apply the same
estimate to a following start because the native seeker must reach it.
The end seeker reads through the first row beyond the frame.
A following start also advances FIRST_VALUE and NTH_VALUE, while
LEAD and LAG always count from the current row. Never run offset SQL."
  (let* ((size (explain-window-group-size table partition rows))
         (peers (and size order
                     (explain-window-group-size table (append partition (mapcar #'car order)) rows))))
    (unless peers (return-from window-range-lookup-startup-rows nil))
    (flet ((distance (bound)
             (if (atom bound) 0
                 (let* ((arg (second bound))
                        (preceding (eq (first bound) :preceding))
                        (literal (eq (first arg) :const)))
                   (cond ((and literal (eq (second arg) +null+))
                          (return-from window-range-lookup-startup-rows nil))
                         ((and literal (member (expr-type arg) '(:int2 :int4 :int8)))
                          (unless (typep (second arg) '(integer 0 *))
                            (return-from window-range-lookup-startup-rows nil))
                          (if preceding (- (second arg)) (second arg)))
                         ;; Assume an unknown preceding end is positive, as in C.
                         (preceding -1)
                         (t (/ size peers 3)))))))
      (let* ((skip (* peers (max 0 (distance (third frame)))))
             ;; Without an aggregate or LAST_VALUE the unbounded end
             ;; needs no reader. The caller handles partition-wide demand.
             (end (unless (eq (second frame) :unbounded-following)
                    (1+ (* peers (max 0 (1+ (distance (second frame))))))))
             (lookup (max (1+ skip) (or end 1))))
        (dolist (function functions (min size lookup))
          (when (window-row-value-function-p function)
            (let ((demand (window-lookup-startup-rows function table rows frame order partition)))
              (unless demand (return-from window-range-lookup-startup-rows nil))
              (when (member (getf function :kind) '(:first-value :nth-value))
                (incf demand skip)
                ;; IGNORE NULLS checks membership at each step. An ordinary
                ;; NTH_VALUE fetches its target before checking membership.
                (when (and end (eq (getf function :null-treatment) :ignore))
                  (setf demand (min demand end))))
              (setf lookup (max lookup demand)))))))))

(defun explain-window-startup-rows (stage rows table)
  "Combine the furthest lazy lookup with frame demand on the first pull.
The buffered iterator advances ordered peer boundaries even for a
lookup alone. Without ordering only aggregates and LAST_VALUE need the
frame tail. Cap lookahead as in get_windowclause_startup_tuples."
  (let* ((functions (getf stage :functions))
         (frame (getf stage :frame))
         (range-offset-p (eq (first frame) :range-offset))
         (partition (getf stage :partition))
         (order (getf stage :order))
         (tail (or (some #'window-aggregate-descriptor-p functions)
                   (find :last-value functions :key (lambda (f) (getf f :kind)))))
         (whole (or (some #'window-distribution-function-p functions)
                    (and tail (or (eq (second frame) :unbounded-following)
                                  (and (null order) (eq (first frame) :range))))))
         (peers-p (and order (eq (first frame) :range) (eq (second frame) :current)))
         (lookup 1))
    ;; A partition-wide consumer already forces every row, even when
    ;; another lookup has a dynamic offset or skips NULLs.
    (when whole
      (return-from explain-window-startup-rows (explain-window-group-size table partition rows)))
    (when range-offset-p
      (return-from explain-window-startup-rows
        (if (some #'window-row-value-function-p functions)
            (window-range-lookup-startup-rows functions table rows frame order partition)
            (explain-window-group-size table partition rows))))
    (dolist (function functions)
      (when (window-row-value-function-p function)
        (let ((demand (window-lookup-startup-rows function table rows frame order partition)))
          (unless demand
            (return-from explain-window-startup-rows nil))
          (setf lookup (max lookup demand)))))
    (when (and (= lookup 1) (not peers-p))
      (return-from explain-window-startup-rows 1))
    (let ((size (explain-window-group-size table partition rows)))
      (when size
        (cond (peers-p
               (let ((peers (explain-window-group-size table (append partition (mapcar #'car order)) rows)))
                 (when peers (min size (max lookup (1+ peers))))))
              (t (min size lookup)))))))

(defun stored-scalar-call-cost (node)
  "Return the declared cost of a resolved stored call in cpu_operator_cost units."
  (let* ((options (cdddr node))
         (oid (getf options :routine-oid))
         (routine (when oid (or (getf options :portal-inline-routine)
                                (sql-stored-routine-by-oid oid)))))
    (when routine (pg-routine-effective-cost routine))))

(defun planner-scalar-call-cost (node)
  "Use the resolved overload. C charges one operator for a MinMaxExpr."
  (let ((options (cdddr node))
        (name (second node)))
    (cond ((getf options :routine-oid) (stored-scalar-call-cost node))
          ((member name '("least" "greatest") :test #'equal) 1)
          ((or (getf options :builtin-argument-types) (null (third node)))
           (native-procedure-cost (native-procedure-entry name (getf options :builtin-argument-types)))))))

(defun scalar-conversion-cost-units (source target)
  "Price the conversion before any target typmod is enforced.
Follow find_coercion_pathway, preferring pg_cast to the string fallback.
The local pg_proc subset omits type I/O routines. For the built-in scalar
types below C charges one operator each for output and input."
  (unless (and source target) (return-from scalar-conversion-cost-units nil))
  (when (eq source target) (return-from scalar-conversion-cost-units 0))
  (let ((oid (or (fourth (sql-scalar-cast-function source target))
                 (loop for (nil from to function nil method) in +sql-builtin-casts+
                       when (and (eq from source) (eq to target))
                         return (ecase method (#\b 0) (#\f function) (#\i :io))))))
    (cond ((eql oid 0) 0)
          ((eq oid :io) 2)
          (oid (native-procedure-cost (nth-value 1 (sql-native-procedure-by-oid oid))))
          ((member (cond ((member source '(:text :varchar)) target)
                         ((member target '(:text :varchar)) source))
                   '(:int2 :int4 :int8 :numeric :float4 :float8 :bool :uuid :bytea
                     :date :time :timetz :timestamp :timestamptz :interval :json :jsonb))
           2))))

(defun scalar-cast-cost-units (node)
  "Add one built-in call when varchar or numeric must enforce a typmod.
The same relabel rules that preserve datum origins elide widening checks."
  (let* ((input (second node))
         (source (expr-type input))
         (target (expr-type node))
         (typmod (expr-typmod node))
         (cost (scalar-conversion-cost-units source target)))
    (when (and cost (integerp typmod))
      (cond ((or (= typmod -1)
                 (datum-origin-coercion-compatible-p source (or (expr-typmod input) -1) target typmod))
             cost)
            ((member target '(:varchar :numeric)) (1+ cost))))))

(defun scalar-expression-cost-units (expression &optional join)
  "Count operators and resolved calls in a window argument or join comparison.
With JOIN, also return which inputs supply columns. Stored routine costs in the
whole join qualification are charged separately by EXPLAIN-STORED-SCALAR-COST.
Return NIL for an unknown operand or cost."
  (multiple-value-bind (start end width) (when join (join-input-slot-bounds join))
    (let ((left nil) (right nil) (units 0))
      ;; Two finite pg_proc costs can exceed the single-float range.
      (labels ((charge (cost)
                 (cond ((or (null cost) (and (floatp cost) (sb-ext:float-infinity-p cost))) t)
                       (t (incf units (if (floatp cost) (float cost 1.0d0) cost)) nil)))
               (unpriced-p (node walk)
                 (case (first node)
                   (:col
                    (when join
                      (let ((slot (1- (second node))))
                        (cond ((not (<= 0 slot (1- width))) t)
                              ((<= start slot (1- end)) (setf right t) nil)
                              (t (setf left t) nil)))))
                   ((:binop :unary) (charge 1))
                   (:cast (charge (scalar-cast-cost-units node)))
                   (:func
                    (values (or (unless (and join (getf (cdddr node) :routine-oid))
                                  (charge (planner-scalar-call-cost node)))
                                (some walk (third node))) t))
                   (:coalesce (values (some walk (second node)) t))
                   ((:const :bool :parameter :case-test) (values nil t))
                   ((:and :or :not :is-null :is-bool :case :simple-case) nil)
                   (otherwise t))))
        (unless (some-local-plan-expression #'unpriced-p expression)
          (values units (cond ((and left right) :both) (left :left) (right :right))))))))

(defun window-function-cost-units (function moving-offset-p)
  "Price the window call, retained arguments and filter as in cost_windowagg.
Count retained operators even if C would fold constant operands. Return
NIL for unpriced expressions or a moving frame requiring aggregate replay."
  (unless (or (not (window-aggregate-descriptor-p function))
              (if moving-offset-p
                  (bind-moving-aggregate-value function)
                  (member (getf function :kind) '(:count :count-expr :sum :min :max :avg))))
    (return-from window-function-cost-units nil))
  (let ((units 1.0d0))
    (flet ((charge (expr)
             (let ((cost (scalar-expression-cost-units expr)))
               (unless cost (return-from window-function-cost-units nil))
               (incf units cost))))
      (map nil #'charge (aggregate-window-call-arguments (getf function :kind) (getf function :input)))
      (charge (getf function :aggregate-filter)))
    units))

(defun window-key-cost (keys rows)
  "Price each projected input slot once, even when several functions share it."
  (when rows
    (* rows 0.0025d0
       (loop for key in keys
             for units = (scalar-expression-cost-units (window-input-expression key))
             unless units do (return-from window-key-cost nil)
               sum units))))

(defun window-stage-needs-sort-p (stage &optional default)
  "An ordered stage can inherit a sorted input. DEFAULT lets the executor
sort keyed stages without planner metadata while EXPLAIN prices explicit sorts."
  (and (getf stage :sort-required default) (not (getf stage :presorted))))

(defun explain-window-sort-cost (stage rows startup total table)
  "Charge first-group startup and per-group sorting as in cost_incremental_sort."
  (let* ((prefix (getf stage :presorted-prefix))
         (size (when prefix
                 (explain-window-group-size table (mapcar #'car (subseq (window-stage-order stage) 0 prefix)) rows))))
    (if size
        (multiple-value-bind (ignored first-cost group-cost) (explain-sort-cost 0 size size table)
          (declare (ignore ignored))
          (let ((groups (/ rows size)))
            (values rows (+ startup (/ (- total startup) groups) first-cost)
                    ;; Check group boundaries and reset the sort for each group.
                    (+ total (* groups group-cost) (* 0.01d0 rows) (* 0.02d0 groups)))))
        (explain-sort-cost total rows rows table))))

(defun explain-window-cost (stage rows startup total table &optional projected-keys)
  "Apply cost_windowagg CPU charges and prorate run cost by first-frame demand.
As in create_windowagg_path, charge
projected expressions in the target separately from the input path.
This estimates target costs even when execution reuses a stored key."
  (let* ((functions (getf stage :functions))
         (frame (getf stage :frame))
         (moving-head-p (window-frame-head-moves-p frame))
         (moving-offset-p (and moving-head-p (eq (first frame) :range-offset))))
    (unless (and rows startup total (plusp rows))
      (return-from explain-window-cost rows))
    ;; Use the full input as a conservative size estimate. A row lookup
    ;; can leave the partition lazy, without a known queue bound.
    (when (and moving-head-p
               (not (moving-window-extrema-fit-p functions
                                                 (unless (some #'window-row-value-function-p functions) rows))))
      (return-from explain-window-cost rows))
    (when (window-stage-needs-sort-p stage)
      (unless table (return-from explain-window-cost rows))
      (multiple-value-setq (rows startup total) (explain-window-sort-cost stage rows startup total table)))
    (let* ((calls (loop for function in functions
                        for count = (window-function-cost-units function moving-offset-p)
                        unless count do (return-from explain-window-cost rows)
                          sum count))
           (operators (+ calls
                         (length (remove-duplicates (getf stage :partition) :test #'equal))
                         (length (remove-duplicates (mapcar #'car (getf stage :order)) :test #'equal))))
           ;; create_windowagg_path adds target evaluation after prorating startup.
           (projection (window-key-cost projected-keys rows))
           (cost (+ total (* rows (+ 0.01d0 (* 0.0025d0 operators)))))
           (first-rows (and projection (explain-window-startup-rows stage rows table))))
      (if first-rows
          (values rows (+ startup (* (- cost startup) (/ (1- (max 1 (round first-rows))) rows)))
                  (+ cost projection))
          rows))))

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

(defun base-scan-through-filters (node)
  "Recognize an input with unchanged base-table column numbering."
  (loop while (eq (first node) :filter) do (setf node (third node)))
  (when (member (first node) '(:seq-scan :index-scan)) node))

(defun planner-join-distinct-estimate (statistics rows table)
  "Use C's default distinct count, capped by a known input cardinality."
  (max 1 (if statistics
             (pg-column-statistics-distinct-count statistics)
             (min 200 (or rows (table-row-estimate table))))))

(defun planner-equality-key-pairs (join hash-keys)
  "Normalize cross-input equalities into distinct pairs of slots or input expressions.
Left slots address the possibly reordered environment, right slots the
local input. Hash candidates use only the proven keys. Other callers require every ON
term to be an equality before estimating matches from the key distribution."
  (if hash-keys
      (loop with pairs = nil
            for left across (first hash-keys) for right across (second hash-keys)
            do (pushnew (cons left right) pairs :test #'equal)
            finally (return (nreverse pairs)))
      (loop with pairs = nil
            for term in (where-conjuncts (getf join :qual))
            for offsets = (equality-join-key-offsets join term #'common-hash-join-key-type)
            unless offsets return nil
              do (pushnew offsets pairs :test #'equal)
            finally (return (nreverse pairs)))))

(defun planner-key-match-fraction (left-stats right-stats left-rows right-rows left-table right-table)
  "Use eqjoinsel_inner's matched MCVs or its non-NULL distinct-count estimate."
  (let ((left-mcv (when left-stats (pg-column-statistics-most-common-values left-stats)))
        (right-mcv (when right-stats (pg-column-statistics-most-common-values right-stats))))
    (if (and left-mcv right-mcv)
        (explain-equality-join-mcv-selectivity left-stats right-stats left-mcv right-mcv)
        (/ (* (if left-stats (- 1.0d0 (pg-column-statistics-null-fraction left-stats)) 1.0d0)
              (if right-stats (- 1.0d0 (pg-column-statistics-null-fraction right-stats)) 1.0d0))
           (max (planner-join-distinct-estimate left-stats left-rows left-table)
                (planner-join-distinct-estimate right-stats right-rows right-table))))))

(defun explain-equality-join-selectivity (join left right relations &optional left-rows right-rows require-statistics-p
                                                                      (pairs (planner-equality-key-pairs join nil)))
  "Combine key selectivities as in clauselist_selectivity without joint statistics.
Keep base statistics for implied equalities as PostgreSQL does. A noninteger key
denotes a computed operand without statistics. Use the default distinct
count for that side while retaining statistics for a bare column opposite it."
  (let* ((left-scan (and pairs (base-scan-through-filters left)))
         (right-scan (and pairs (base-scan-through-filters right)))
         (left-relation (when left-scan (nth (second left-scan) relations)))
         (right-relation (when right-scan (nth (second right-scan) relations)))
         (left-table (getf left-relation :table))
         (right-table (getf right-relation :table)))
    (when (and left-table right-table)
      (let ((base (if (getf join :reordered) (getf left-relation :offset 0) 0))
            (fraction 1.0d0))
        (loop for (a . b) in pairs
              for left-stats = (when (and (integerp a) (or (eq (first left) :seq-scan) (implied-equality-filter-p left)))
                                 (table-statistics-column left-table (- (1+ a) base)))
              for right-stats = (when (and (integerp b) (or (eq (first right) :seq-scan) (implied-equality-filter-p right)))
                                  (table-statistics-column right-table (1+ b)))
              do (when (and require-statistics-p (not (and left-stats right-stats)))
                   (return-from explain-equality-join-selectivity nil))
                 (setf fraction (* fraction (planner-key-match-fraction
                                             left-stats right-stats left-rows right-rows left-table right-table))))
        fraction))))

(defun join-inequality-cost-units (join term)
  "Count operators in a scalar comparison that references both join inputs.
A restriction on one input needs column statistics instead of scalarltjoinsel.
Reject unknown operands and outer references to avoid guessing their slots."
  (when (and (eq (first term) :binop)
             (member (second term) '("<" "<=" ">" ">=") :test #'equal)
             (not (getf join :qual-prefix-width)))
    (multiple-value-bind (units side) (scalar-expression-cost-units term join)
      (when (eq side :both) units))))

(defun explain-join-row-estimate (join left-rows right-rows matches)
  "Apply calc_joinrel_size_estimate's preserved-side floor after all ON terms."
  (max (case (getf join :type)
         (:left left-rows)
         (:right right-rows)
         (:full (max left-rows right-rows))
         (otherwise 1))
       (round matches)))

(defun join-equality-filter-estimates (join term match-fraction)
  "Price equality or its negator as a filter on candidate pairs.
Each operand must use just one input. Only direct columns or their
planner-visible aliases can supply statistics. Do not invent a hash key."
  (declare (dynamic-extent match-fraction))
  (let ((a (third term)) (b (fourth term)))
    (when (and (not (getf join :qual-prefix-width))
               (common-hash-join-key-type (expr-type a) (expr-type b)))
      (multiple-value-bind (a-cost a-side) (scalar-expression-cost-units a join)
        (multiple-value-bind (b-cost b-side) (scalar-expression-cost-units b join)
          (when (and (member a-side '(:left :right)) (member b-side '(:left :right))
                     (not (eq a-side b-side)))
            (when (eq a-side :right) (rotatef a b))
            (let* ((left (planner-column-reference a))
                   (right (planner-column-reference b))
                   (pair (cons (when left (1- (second left)))
                               (when right (- (1- (second right)) (join-input-slot-bounds join)))))
                   (fraction (funcall match-fraction (list pair))))
              (when fraction
                (values (if (equal (second term) "<>") (- 1.0d0 fraction) fraction)
                        (+ 1 a-cost b-cost))))))))))

(defun explain-join-qual-estimates (node relations outer-rows inner-rows)
  "Return candidate selectivity, residual selectivity and cost per candidate.
Hash keys restrict candidates before the filter runs. Nested loops evaluate
every comparison on the Cartesian product. Decline an unknown nested-loop
term because no other predicate bounds its candidates."
  (let* ((join (second node))
         (keys (getf join :hash-keys))
         (qual (getf join :qual))
         (terms (where-conjuncts (if keys (getf join :hash-residual qual) qual)))
         (pairs (when keys (planner-equality-key-pairs join keys))) (factor 1.0d0) (units 0))
    (flet ((match-fraction (offsets)
             (when offsets
               (explain-equality-join-selectivity
                join (third node) (fourth node) relations outer-rows inner-rows nil offsets))))
      (dolist (term terms)
        ;; Combine distinct bare keys once. Computed comparisons and
        ;; disjunctions restrict the output only after candidate selection.
        (let ((pair (unless keys (equality-join-key-offsets join term #'common-hash-join-key-type))))
          (cond (pair (pushnew pair pairs :test #'equal) (incf units))
                ((and (eq (first term) :bool) (eq (second term) t)))
                (t
                 (multiple-value-bind (fraction cost)
                     (explain-boolean-qual-estimates term join #'match-fraction)
                   (cond (fraction (incf units cost) (setf factor (* factor fraction)))
                         ((not keys) (return-from explain-join-qual-estimates nil))))))))
      (let* ((fraction (match-fraction pairs))
             (calls (explain-stored-scalar-cost (list qual)))
             (cost (when calls (+ (* units 0.0025d0) calls))))
        (cond (keys (values (or fraction 0.01d0) factor cost))
              ((or fraction (null pairs))
               (values 1.0d0 (* factor (or fraction 1.0d0)) cost)))))))

(defun hash-input-expression-cost (keys rows)
  "Charge computed hash operands on input rows, before candidate filtering."
  (* rows 0.0025d0
     (loop for key across keys unless (integerp key)
           sum (or (scalar-expression-cost-units key) 1))))

(defun explain-hash-join-estimates (node outer inner relations)
  "Estimate input, hash and match work, including spill before the first output."
  (let* ((join (second node))
         (outer-rows (plan-node-metadata-estimated-rows outer))
         (inner-rows (plan-node-metadata-estimated-rows inner))
         (outer-cost (plan-node-metadata-estimated-cost outer))
         (inner-cost (plan-node-metadata-estimated-cost inner)))
    (when (and outer-rows inner-rows)
      (multiple-value-bind (selectivity filter-factor filter-cost)
          (explain-join-qual-estimates node relations outer-rows inner-rows)
        (let* ((candidates (* outer-rows inner-rows selectivity))
               (rows (explain-join-row-estimate join outer-rows inner-rows (* candidates filter-factor)))
               (spill-pages (getf join :hash-spill-pages)))
          (if (and outer-cost inner-cost filter-cost)
              (let* ((keys (getf join :hash-keys))
                     (outer-hash (hash-input-expression-cost (first keys) outer-rows))
                     (inner-hash (hash-input-expression-cost (second keys) inner-rows))
                     (input-cost (+ outer-cost inner-cost outer-hash inner-hash
                                    (* +hash-join-input-cpu-cost+ (+ outer-rows inner-rows))))
                     (build-left-p (getf join :build-left-p))
                     (probe (if build-left-p inner outer))
                     (build-cost (if build-left-p outer-cost inner-cost))
                     (build-rows (if build-left-p outer-rows inner-rows)))
                (values rows
                        (if spill-pages
                            (+ input-cost spill-pages)
                            (+ build-cost (if build-left-p outer-hash inner-hash) (* +hash-join-input-cpu-cost+ build-rows)
                               (or (plan-node-metadata-estimated-startup-cost probe) 0.0d0)))
                        (+ input-cost (* 2 (or spill-pages 0))
                           (* (+ +join-pair-cpu-cost+ filter-cost) (max 1 (round candidates))))))
              rows))))))

(defun explain-nested-loop-estimates (node outer inner relations)
  "Estimate independent nested loops with Cartesian, comparison or routine predicates."
  (let* ((join (second node))
         (right (fourth node))
         (outer-rows (plan-node-metadata-estimated-rows outer))
         (inner-rows (plan-node-metadata-estimated-rows inner)))
    (when (and outer-rows inner-rows
               (member (getf join :type) '(:inner :cross :left))
               (not (physical-join-rescans-inner-p join right)))
      (multiple-value-bind (candidate-factor selectivity filter-cost)
          (explain-join-qual-estimates node relations outer-rows inner-rows)
        (when selectivity
          (let* ((candidates (* outer-rows inner-rows candidate-factor))
                 (rows (explain-join-row-estimate join outer-rows inner-rows (* candidates selectivity)))
                 (relation (when (member (first right) '(:seq-scan :index-scan))
                             (nth (second right) relations)))
                 (outer-total (plan-node-metadata-estimated-cost outer)))
            (if (and outer-total filter-cost (plan-node-metadata-estimated-cost inner)
                     (getf relation :table) (getf relation :path))
                (values rows
                        (+ (plan-node-metadata-estimated-startup-cost outer)
                           (plan-node-metadata-estimated-startup-cost inner))
                        (+ outer-total
                           (nested-loop-inner-path-cost (getf relation :table) (getf relation :path) outer-rows)
                           (* (+ +join-pair-cpu-cost+ filter-cost) candidates)))
                rows)))))))

(defun explain-stored-scalar-cost (expressions)
  "Sum declared per-call costs in local scalar expressions, or return NIL for infinity."
  (let ((cost 0.0d0))
    (dolist (expression expressions)
      (some-local-plan-expression
       (lambda (node walk)
         (declare (ignore walk))
         (let ((value (when (eq (first node) :func) (stored-scalar-call-cost node))))
           (when value
             (when (sb-ext:float-infinity-p value)
               (return-from explain-stored-scalar-cost nil))
             (incf cost value)))
         nil)
       expression))
    (* 0.0025d0 cost)))

(defun explain-projection-estimates (targets rows startup total)
  "Charge retained scalar calls per projected row."
  (if (and rows total)
      (let ((cost (explain-stored-scalar-cost (mapcar (lambda (target) (getf target :expr)) targets))))
        (if cost (values rows startup (+ total (* rows cost))) rows))
      (values rows startup total)))

(defun explain-boolean-qual-estimates (qual &optional join match-fraction)
  "Return selectivity and operator count for a fully recognized Boolean tree.
Without JOIN only stored routines qualify. Their calls are charged separately.
JOIN enables inequalities. MATCH-FRACTION also enables = and <> filters and
accepts a list of normalized (left . right) slot pairs, NIL for computed inputs.
Combine OR branches as in clauselist_selectivity_or, charging both branches
as cost_qual_eval does even when execution can short-circuit."
  (case (first qual)
    (:func (when (getf (cdddr qual) :routine-oid) (values (/ 1.0d0 3) 0)))
    (:binop
     (if (and match-fraction (member (second qual) '("=" "<>") :test #'equal))
         (join-equality-filter-estimates join qual match-fraction)
         (let ((units (and join (join-inequality-cost-units join qual))))
           (when units (values (/ 1.0d0 3) units)))))
    (:not
     ;; C can push NOT into a comparison and estimate its negator instead.
     (let ((child (explain-boolean-qual-estimates (second qual))))
       (when child (values (- 1.0d0 child) 0))))
    ((:and :or)
     (multiple-value-bind (left left-units) (explain-boolean-qual-estimates (second qual) join match-fraction)
       (when left
         (multiple-value-bind (right right-units) (explain-boolean-qual-estimates (third qual) join match-fraction)
           (when right
             (values (if (eq (first qual) :and)
                         (* left right)
                         (- (+ left right) (* left right)))
                     (+ left-units right-units)))))))))

(defun planner-filter-selectivity-with-routines (table conjuncts)
  "Combine column statistics with the default estimates for routine predicates."
  (let ((routine-selectivity 1.0d0)
        (column-quals nil))
    (dolist (qual conjuncts)
      (let ((factor (explain-boolean-qual-estimates qual)))
        (if factor
            (setf routine-selectivity (* routine-selectivity factor))
            (push qual column-quals))))
    (let ((column-selectivity (planner-filter-selectivity table (nreverse column-quals))))
      (when column-selectivity (* column-selectivity routine-selectivity)))))

(defun planner-routine-filter-cost-adjustment (conjuncts index-quals)
  "Add residual routine costs and remove the generic charge for routine-only quals."
  (let* ((uncovered (if index-quals
                        (remove-if (lambda (qual) (member qual index-quals :test #'equal)) conjuncts)
                        conjuncts))
         (routine-cost (explain-stored-scalar-cost uncovered)))
    (when routine-cost
      (- routine-cost (planner-filter-cpu-cost 1 (count-if #'explain-boolean-qual-estimates uncovered))))))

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

(defun window-stage-order (stage)
  "Partition columns precede the peer keys and use default ascending order."
  (nconc (mapcar #'list (getf stage :partition)) (getf stage :order)))

(defun window-stage-order-prefix-length (stage order &optional targets)
  "Count matching keys in a prefix of the order guaranteed by STAGE, including NULL placement.
Both window and final keys refer to shared projected slots. Final aliases
and ordinals need TARGETS. Array sorts can require additional checks."
  (if (getf stage :sort-required)
      (loop with available = (window-stage-order stage)
            for entry in order
            for expected = (pop available)
            for key = (planner-order-expression entry targets)
            while (and expected (eq (cdr entry) (cdr expected))
                       (eq (first key) :col)
                       (not (sql-array-element-type (expr-type key)))
                       (analyzed-expression-identical-p key (car expected)))
            count t)
      0))

(defun window-stage-satisfies-order-p (stage order &optional targets)
  "Check a prefix of the order guaranteed by STAGE, including NULL placement.
Both window and final keys refer to shared projected slots. Final aliases
and ordinals need TARGETS. Array sorts can require additional checks."
  (and (getf stage :sort-required)
       (= (length order) (window-stage-order-prefix-length stage order targets))))

(defun window-satisfies-order-p (projection order)
  "Match final ORDER BY against the last WindowAgg stage."
  (and (eq (first projection) :project) (eq (first (third projection)) :window)
       (window-stage-satisfies-order-p (second (third projection)) order (second projection))))

(defun finish-select-plan-tree (input prepared physical-p &optional ordered-input-p)
  "Add final ordering and limit nodes to INPUT.
For sorted DISTINCT, omit ORDER BY keys pruned as constant from the final sort
as well. A physical ordered limit can use the bounded top-N node."
  (let* ((with-ties-p (getf prepared :with-ties-p))
         (distinct-on (getf prepared :distinct-on-indices))
         (order (when (or distinct-on with-ties-p (not ordered-input-p)) (getf prepared :order))))
    (when (and (not distinct-on) (not with-ties-p) (getf prepared :distinct)
               (eq (select-distinct-plan-kind prepared t) :sorted-distinct))
      (let ((keys (select-distinct-keys prepared)))
        (setf order (remove-if-not
                     (lambda (entry) (find (second (car entry)) keys :key #'second))
                     order))))
    (when (and order physical-p (not distinct-on) (not with-ties-p)
               (window-satisfies-order-p input order))
      (setf ordered-input-p t order nil))
    (when order
      (setf input (list :sort order input))
      (when distinct-on
        (setf input (list (if (getf prepared :distinct-on-hash-p) :hash-distinct-on :distinct-on)
                          distinct-on input (getf prepared :explicit-order-count)))))
    (let ((limit (getf prepared :limit))
          (offset (getf prepared :offset)))
      (when (or limit offset)
        (setf input
              (cond (with-ties-p (list :limit limit input nil offset :with-ties))
                    (offset (list :limit limit input (when ordered-input-p (getf prepared :order)) offset))
                    ((and physical-p order (not distinct-on) (integerp limit)
                          (not (postponable-sort-project-set input (third input))))
                     (list :top-n order limit (third input)))
                    (t (list* :limit limit input
                              (when ordered-input-p (list (getf prepared :order)))))))))
    input))

(defun set-operation-plan-specification (prepared)
  "Match PostgreSQL's available sort and hash strategies for the output keys."
  (let* ((kind (getf prepared :set-operation))
         (keys (mapcar (lambda (target) (getf target :expr)) (getf prepared :targets)))
         (types (mapcar #'expr-type keys))
         (sort-p (some (lambda (type) (member type '(:record :record-array))) types)))
    (when (and sort-p (some #'sql-hash-only-type-p types))
      (ereport "0A000" "could not implement ~a" (sql-set-operation-name kind)
               :detail "Some of the datatypes only support hashing, while others only support sorting."))
    (list kind (if sort-p :sorted :hashed) keys)))

(defun plan-prepared-union (prepared physical-only-p)
  (let* ((relations nil) (logical-arms nil) (physical-arms nil)
                         (kind (getf prepared :set-operation))
                         (spec (when (member kind '(:intersect :intersect-all :except :except-all))
                                 (set-operation-plan-specification prepared))))
    (loop for arm in (list (getf prepared :left) (getf prepared :right))
          for coercions in (getf prepared :coercions)
          for child = (plan-prepared-select arm :physical-only-p physical-only-p)
          for offset = (length relations)
          do (unless physical-only-p
               (push (list coercions (rebase-select-plan-tree (query-plan-logical child) offset))
                     logical-arms))
             (push (list coercions (rebase-select-plan-tree (query-plan-physical child) offset))
                   physical-arms)
             (setf relations (append relations (getf (query-plan-prepared child) :relations))))
    (plan-expression-subqueries prepared)
    (setf relations (append relations (expression-subquery-relations prepared)))
    (labels ((union-tree (arms physical-p)
               (let* ((arms (nreverse arms))
                      (definition (getf prepared :recursive-cte))
                      (tree (if definition
                                (list :recursive-union definition
                                      (second (first arms)) (second (second arms))
                                      (mapcar #'first arms))
                                (if spec (list :set-op spec (list :append arms t)) (list :append arms)))))
                 (when (and (not definition) (eq kind :union))
                   (setf tree (list (select-distinct-plan-kind prepared physical-p)
                                    (select-distinct-keys prepared)
                                    tree)))
                 (finish-select-plan-tree tree prepared physical-p))))
      (finish-query-plan prepared relations (unless physical-only-p (union-tree logical-arms nil))
                         (union-tree physical-arms t) nil))))
