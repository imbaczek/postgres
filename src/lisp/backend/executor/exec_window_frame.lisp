;;;; Bind moving and replaying aggregates to frame boundaries.

(in-package #:pg)

(declaim (inline adjust-window-integer-sum))

(defun adjust-window-integer-sum (total value type direction)
  "Match C's checked addition and wrapping inverse for moving int2/int4 SUM and AVG."
  (let ((updated (if (plusp direction) (+ total value) (- total value))))
    (cond ((or (not (eq type :int8)) (typep updated '(signed-byte 64))) updated)
          ((minusp direction) (sql-wrap-signed-int64 updated))
          (t (ereport "22003" "bigint out of range")))))

(defun make-moving-window-extremum (kind size)
  "Keep up to SIZE candidates, including ties in arrival order.
Signal overflow to the bounded aggregator only after removing dominated
values. COUNT is the non-NULL frame count, reset on disjoint frames."
  (let ((queue (make-array size :element-type '(signed-byte 64)))
        (minimum-p (eq kind :min))
        (head 0) (used 0))
    (labels ((slot (index)
               (let ((offset (+ head index)))
                 (if (< offset size) offset (- offset size)))))
      (lambda (value direction count)
        (cond ((plusp direction)
               (when (= count 1) (setf head 0 used 0))
               (loop while (and (plusp used)
                                (let ((last (aref queue (slot (1- used)))))
                                  (if minimum-p (< value last) (> value last))))
                     do (decf used))
               (when (= used size) (throw 'window-extrema-full nil))
               (setf (aref queue (slot used)) value)
               (incf used))
              ((= value (aref queue head))
               (setf head (slot 1))
               (decf used)))
        (if (plusp used) (aref queue head) +null+)))))

(defun adjust-integer-window-frame (reader rows input-readers transitions counts totals direction)
  "Add or remove rows using a count, a sum type or an extremum queue."
  (declare (type simple-vector input-readers transitions counts totals))
  (dotimes (index rows)
    (multiple-value-bind (item present) (sql-iterator-next reader)
      (unless present (error "Window frame exceeded its partition"))
      (loop for read-value across input-readers for transition across transitions for slot from 0
            for value = (funcall read-value (cdr item))
            unless (eq value +null+)
              do (incf (aref counts slot) direction)
                 (when transition
                   (setf (aref totals slot)
                         (if (functionp transition)
                             (funcall transition value direction (aref counts slot))
                             (adjust-window-integer-sum (aref totals slot) value transition direction))))))))

(defun make-invertible-window-range-aggregator (store aggregates input-readers capacity)
  "Maintain counts, sums, averages, Boolean results and extrema with one reader per boundary.
The caller consumes the borrowed result vector before advancing either reader."
  (multiple-value-bind (entering enter-position)
      (make-window-partition-reader store :bookmark-p t)
    (multiple-value-bind (leaving leave-position)
        (make-window-partition-reader store :bookmark-p t)
      (let* ((transitions (map 'simple-vector (lambda (item)
                                                ;; AVG returns numeric even with a checked int8 accumulator.
                                                (case (getf item :kind)
                                                  ((:min :max)
                                                   (make-moving-window-extremum
                                                    (getf item :kind) capacity))
                                                  (:sum (getf item :type))
                                                  ((:bool-and :bool-or :every) :int8)
                                                  (:avg (if (eq (expr-type (getf item :input)) :int8)
                                                            :numeric :int8))))
                               aggregates))
             (kinds (map 'simple-vector (lambda (item) (getf item :kind)) aggregates))
             (counts (make-array (length aggregates) :initial-element 0))
             (totals (make-array (length aggregates) :initial-element 0))
             (results (make-array (length aggregates)))
             (head nil) (next 0))
        (values
         (lambda (head-bookmark tail)
           (let ((new-head (car head-bookmark)))
             (cond ((or (null head) (>= new-head next))
                    ;; Disjoint frames can discard all old state without reading it.
                    (fill counts 0)
                    (fill totals 0)
                    (funcall enter-position head-bookmark)
                    (funcall leave-position head-bookmark)
                    (setf next new-head))
                   ((> new-head head)
                    (adjust-integer-window-frame leaving (- new-head head) input-readers transitions counts totals -1)))
             (setf head new-head)
             (when (> tail next)
               (adjust-integer-window-frame entering (- tail next) input-readers transitions counts totals 1)
               (setf next tail))
             (loop for kind across kinds for slot from 0
                   for count across counts for total across totals for transition across transitions
                   do (setf (aref results slot)
                            (cond ((not transition) count)
                                  ((zerop count) +null+)
                                  (t (case kind
                                       (:avg (sql-numeric-division total count))
                                       (:bool-or (plusp total))
                                       ((:bool-and :every) (= count total))
                                       (otherwise total))))))
             results))
         entering leaving)))))

(defun make-replaying-window-aggregator (store aggregates)
  (multiple-value-bind (reader position)
      (make-window-partition-reader store :bookmark-p t :mode :lookup)
    (let ((head nil) (next 0)
                     (transition (make-window-transition :read-inputs (bind-window-aggregate-inputs aggregates))))
      (values
       (lambda (head-bookmark tail)
         (unless (eql head (car head-bookmark))
           (reset-window-aggregates transition aggregates)
           (setf head (car head-bookmark) next head)
           (funcall position head-bookmark))
         (loop while (< next tail)
               do (multiple-value-bind (item present row-origins toast presence) (sql-iterator-next reader)
                    (declare (ignore toast))
                    (unless present (error "Window frame exceeded its partition"))
                    (let ((*query-row-origins* row-origins)
                          (*query-row-presence* presence))
                      (step-window-aggregates transition aggregates (cdr item))))
                  (incf next))
         (values (aggregate-transition-results (window-transition-states transition) aggregates nil)
                 (window-transition-origins transition)))
       (lambda () (close-aggregate-transition-states (window-transition-states transition)))))))

(defun make-bounded-window-aggregator (store aggregates readers capacity)
  "Replay from the current head only if a candidate queue fills.
Wide frames can have few candidates after FILTER, NULLs and domination.
Only replayable inputs reach this path, so a partially advanced frame
can be discarded and evaluated again without duplicating side effects.
The partition store owns the inverse readers. Close them early on a switch
to release spill streams and buffers before opening the replay reader."
  (multiple-value-bind (step entering leaving)
      (make-invertible-window-range-aggregator store aggregates readers capacity)
    (if (or (zerop capacity) (= capacity (query-row-spool-count (query-replay-store-spool store))))
        step
        (let ((close nil))
          (values
           (lambda (head tail)
             (block advance
               (unless close
                 (catch 'window-extrema-full
                   (return-from advance (funcall step head tail)))
                 (setf step nil)
                 (unwind-protect (close-sql-iterator entering) (close-sql-iterator leaving))
                 (multiple-value-setq (step close) (make-replaying-window-aggregator store aggregates)))
               (funcall step head tail)))
           (lambda () (when close (funcall close))))))))

(defun make-window-frame-aggregator (store aggregates moving-head-p)
  "Reuse an append-only prefix, use exact inverse steps, or replay from the head."
  (when (every (lambda (descriptor)
                 (and (eq (getf descriptor :kind) :count)
                      (not (getf descriptor :aggregate-filter))))
               aggregates)
    (let ((results (make-array (length aggregates))))
      (return-from make-window-frame-aggregator
        (lambda (head tail)
          (fill results (max 0 (- tail (car head))))))))
  (when moving-head-p
    (let* ((spool (query-replay-store-spool store))
           (size (and (query-replay-store-eof-p store) (query-row-spool-count spool)))
           (capacity (moving-window-extrema-capacity aggregates size spool))
           (readers (map 'simple-vector #'bind-moving-aggregate-input aggregates)))
      (when (and capacity (every #'identity readers))
        (return-from make-window-frame-aggregator
          (make-bounded-window-aggregator store aggregates readers capacity)))))
  (make-replaying-window-aggregator store aggregates))
