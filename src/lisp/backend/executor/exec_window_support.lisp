;;;; Share window function and moving-frame eligibility between costing and execution.

(in-package #:pg)

(defun window-distribution-function-p (descriptor)
  (member (getf descriptor :kind) '(:percent-rank :cume-dist :ntile)))

(defun window-row-value-function-p (descriptor)
  (member (getf descriptor :kind) '(:lead :lag :first-value :last-value :nth-value)))

(defun window-ranking-function-p (function)
  (member (getf function :kind) '(:row-number :rank :dense-rank)))

(defun window-frame-function-p (function)
  (not (or (window-distribution-function-p function)
           (window-row-value-function-p function))))

(defun window-aggregate-descriptor-p (function)
  (and (window-frame-function-p function) (not (window-ranking-function-p function))))

(defun fixed-window-lookback (function)
  "Return a constant signed distance, positive for backward searches."
  (let ((kind (getf function :kind)))
    (when (member kind '(:lag :lead))
      (let* ((offset (second (getf function :input)))
             (distance (cond ((null offset) 1)
                             ((eq (first offset) :const) (second offset)))))
        (when (integerp distance)
          (if (eq kind :lag) distance (- distance)))))))

(defun window-filter-replayable-p (filter)
  "Recognize predicates that can be reevaluated from a values-only frame row.
Match nodeWindowAgg's exclusion of volatile expressions and subplans. The
values-only reader also rules out expressions that need source presence."
  (not (some-local-plan-expression
        (lambda (node walk)
          (declare (ignore walk))
          (not (member (first node) '(:col :const :bool :parameter
                                      :binop :unary :cast :and :or :not
                                      :is-null :is-bool))))
        filter)))

(defun bind-moving-aggregate-value (descriptor)
  "Return a values-only argument reader when inverse transitions are safe.
The window expression binder admits only replayable computations. COUNT
also accepts any direct column or constant because it only tests for NULL."
  (let ((input (getf descriptor :input)))
    (when (and (not (getf descriptor :aggregate-sort))
               (window-filter-replayable-p (getf descriptor :aggregate-filter)))
      (case (getf descriptor :kind)
        (:count (constantly t))
        (:count-expr
         (if (member (first input) '(:col :const))
             (bind-simple-scalar-expression input :row)
             (bind-integer-aggregate-expression input t)))
        ((:bool-and :bool-or :every)
         ;; Like bool_accum and bool_accum_inv, keep both the non-NULL
         ;; count and the true count. The integer frame already tracks both
         ;; if true contributes one, false zero and SQL NULL neither.
         (let ((read-value (if (member (first input) '(:col :const :parameter))
                               (bind-simple-scalar-expression input :row)
                               (bind-integer-comparison-value input))))
           (when read-value
             (lambda (row)
               (sql-strict-let ((value (funcall read-value row)))
                 (if value 1 0))))))
        ((:sum :avg :min :max)
         (when (member (expr-type input) '(:int2 :int4 :int8))
           (bind-integer-aggregate-expression input t)))))))

(defun window-frame-head-moves-p (frame)
  (if (eq (first frame) :range-offset)
      (not (eq (third frame) :unbounded-preceding))
      (eq (third frame) :current)))

(defun moving-window-extrema-capacity (functions size &optional spool)
  "Divide the remaining work memory among signed 64-bit candidate queues.
Zero means no queues are needed. NIL means replay is required, including
lazy stores whose retained rows can still grow."
  (let ((queues (count-if (lambda (item) (member (getf item :kind) '(:min :max))) functions)))
    (cond ((zerop queues) 0)
          (size
           (let* ((bytes (if spool
                             (- (query-row-spool-memory-limit spool) (query-row-spool-memory-bytes spool))
                             (effective-query-work-memory-bytes)))
                  (capacity (min size (floor (- (floor bytes queues) 128) 8))))
             (when (plusp capacity) capacity))))))

(defun moving-window-extrema-fit-p (functions size &optional spool)
  "Only price inverse transitions when even a partition-wide frame fits."
  (let ((capacity (moving-window-extrema-capacity functions size spool)))
    (and capacity (or (zerop capacity) (= capacity size)))))

(defun bind-moving-aggregate-input (descriptor)
  "Like advance_windowaggregate, apply FILTER before evaluating the argument.
Return NIL if an entering or leaving row would need general frame replay."
  (let ((read-value (bind-moving-aggregate-value descriptor))
        (filter (getf descriptor :aggregate-filter)))
    (if (and read-value filter)
        (let ((test (or (bind-integer-row-comparison filter)
                        (lambda (row) (aggregate-filter-passes-p filter row)))))
          (lambda (row) (if (funcall test row) (funcall read-value row) +null+)))
        read-value)))
