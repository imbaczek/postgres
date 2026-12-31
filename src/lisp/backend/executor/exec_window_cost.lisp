;;;; Window group size, startup lookahead and per-row cost estimates.

(in-package #:pg)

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
