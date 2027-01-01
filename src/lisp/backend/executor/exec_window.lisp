;;;; Project window results and advance partition and peer transitions.
(in-package #:pg)

(defun window-rank-step (row-position prior-rank prior-dense peer)
  (if peer (list prior-rank prior-dense) (list row-position (1+ prior-dense))))

(defun window-key-prefix-equal-p (left right count)
  "Compare the partition prefix or all partition and peer keys of a stage."
  (loop for i below count always (zerop (order-compare (aref left i) (aref right i)))))

(defun window-key-equal-p (left right)
  (and (= (length left) (length right))
       (window-key-prefix-equal-p left right (length left))))

(defun window-aggregate-inputs (aggregates environment)
  ;; Copy evaluated inputs before transition state can retain them across rows.
  (let ((values (make-array (length aggregates) :initial-element +null+))
        (origins (and *datum-origin-capture* (make-array (length aggregates) :initial-element nil))))
    (loop for descriptor in aggregates for i from 0
          for expression = (getf descriptor :input)
          for filter = (getf descriptor :aggregate-filter)
          if (not (aggregate-filter-passes-p filter environment))
            do (setf (aref values i) :aggregate-filter-rejected)
          else when expression
                 do (multiple-value-bind (value origin)
                        (if *datum-origin-capture*
                            (eval-expr-with-origin expression environment *query-row-origins*)
                            (values (eval-expr expression environment) nil))
                      (setf (aref values i) (copy-query-datum value))
                      (when origins (setf (aref origins i) origin))))
    (values values origins)))

(defun window-project-row (result functions results position rank dense)
  "Fill a private padded output vector after transition evaluation.
Decoration and the output replay reader both return a fresh vector.
Aggregate values can still be shared across peers and need their own copy."
  (let ((aggregate-index 0))
    (dolist (function functions result)
      (setf (aref result (getf function :slot))
            (case (getf function :kind)
              (:row-number position) (:rank rank) (:dense-rank dense)
              (otherwise (prog1 (copy-query-datum (aref results aggregate-index))
                           (incf aggregate-index))))))))

(defun window-pad-origins (origins width)
  (when *datum-origin-capture*
    (let ((result (make-array width :initial-element nil)))
      (when origins (replace result origins :end1 (min width (length origins))))
      result)))

(defun window-output-origins (origins width functions &optional transition-origins)
  (let ((result (window-pad-origins origins width)) (aggregate-index 0))
    (when result
      (dolist (function functions)
        (setf (aref result (getf function :slot))
              (if (member (getf function :kind) '(:row-number :rank :dense-rank))
                  nil
                  (prog1 (and transition-origins (aref transition-origins aggregate-index))
                    (incf aggregate-index))))))
    result))

(defun window-input-with-origins (environment expressions origins output-width)
  (let* ((width (length environment))
         (values (make-array (or output-width (+ width (length expressions))) :initial-element +null+))
         (result-origins (window-pad-origins origins (length values))))
    (replace values environment)
    (loop for expression in expressions for i from width
          do (multiple-value-bind (value origin)
                 (if *datum-origin-capture*
                     (eval-expr-with-origin expression environment origins)
                     (values (eval-expr expression environment) nil))
               (setf (aref values i) value)
               (when result-origins (setf (aref result-origins i) origin))))
    (values values result-origins)))

(defstruct window-transition
  states origins read-inputs scalar-kinds scalar-results
  partition-key peer-key (position 0) (rank 1) (dense 1))

(defun bind-window-aggregate-inputs (aggregates)
  "Reuse the argument vector until the transition step consumes it.
Bind checked integer operations once per stage. Other inputs still need
ordinary evaluation and a private copy if retained by the transition."
  (when aggregates
    (labels ((bind-expression (expression)
               (bind-integer-aggregate-expression expression t))
             (bind-input (descriptor)
               (let* ((input (getf descriptor :input))
                      (filter (getf descriptor :aggregate-filter))
                      (read-value (cond ((null input) (constantly +null+))
                                        ((and (member (expr-type input) '(:int2 :int4 :int8))
                                              (bind-expression input)))
                                        (t (lambda (row) (copy-query-datum (eval-expr input row)))))))
                 (if filter
                     (let ((test (or (bind-expression filter) (lambda (row) (aggregate-filter-passes-p filter row)))))
                       (lambda (row)
                         (if (eq t (funcall test row)) (funcall read-value row) :aggregate-filter-rejected)))
                     read-value))))
      (let ((readers (mapcar #'bind-input aggregates))
            (inputs (make-array (length aggregates))))
        (lambda (row)
          (loop for reader in readers for slot from 0
                do (setf (svref inputs slot) (funcall reader row)))
          inputs)))))

(defun bind-scalar-window-group (transition aggregates)
  "Prepare reusable scalar state and result vectors for one group iterator.
Interval totals and floating averages have separate accumulators. Keep
the general reset and result paths for those and for captured origins."
  (when (and aggregates (not *datum-origin-capture*) (not *statement-statistics-store*)
             (every (lambda (descriptor)
                      (and (plain-scalar-aggregate-p descriptor)
                           (case (getf descriptor :kind)
                             (:avg (not (member (getf descriptor :type) '(:interval :float8))))
                             (:sum (not (eq (getf descriptor :type) :interval)))
                             (t t))))
                    aggregates))
    (setf (window-transition-scalar-kinds transition)
          (map 'vector (lambda (descriptor) (getf descriptor :kind)) aggregates)
          (window-transition-states transition) (make-aggregate-transition-states aggregates)
          (window-transition-scalar-results transition) (make-array (length aggregates)))))

(defun window-group-results (transition aggregates)
  "Return results until the next group. Projection copies values into private rows."
  (let ((results (window-transition-scalar-results transition))
        (states (window-transition-states transition)))
    (if results
        (map-into results #'scalar-aggregate-transition-result states)
        (aggregate-transition-results states aggregates nil))))

(defun step-window-aggregates (transition aggregates environment)
  (let ((states (window-transition-states transition))
        (read-inputs (window-transition-read-inputs transition)))
    (when (window-transition-scalar-kinds transition)
      (return-from step-window-aggregates
        (step-scalar-aggregate-states states (window-transition-scalar-kinds transition)
                                      (funcall read-inputs environment))))
    (multiple-value-bind (inputs input-origins)
        (if (and read-inputs (not *datum-origin-capture*) (not *statement-statistics-store*))
            (funcall read-inputs environment)
            (window-aggregate-inputs aggregates environment))
      (step-aggregate-transition-origins states aggregates inputs input-origins
                                         (window-transition-origins transition) 0)
      (step-aggregate-transition-states states aggregates inputs 0))))

(defun reset-scalar-window-states (transition)
  "Restart private states without closing and reopening a group per frame.
Only plain scalar aggregates with no owned buffers use this path."
  ;; A previous MIN/MAX may own a large datum. Drop the snapshot before
  ;; evaluating any inputs of the next frame, including a streaming ROWS frame.
  (fill (window-transition-scalar-results transition) nil)
  (let ((states (window-transition-states transition)))
    (loop for kind across (window-transition-scalar-kinds transition)
          for index from 0
          do (ecase kind
               ((:count :count-expr) (setf (svref states index) 0))
               ((:min :max :bool-and :bool-or :every) (setf (svref states index) +null+))
               (:sum (setf (sum-transition-value (svref states index)) +null+))
               (:avg (let ((state (svref states index)))
                       (setf (average-transition-count state) 0
                             (average-transition-sum state) 0)))))))

(defun reset-window-aggregates (transition aggregates)
  "Restart frame state without rebuilding the argument readers."
  (when (window-transition-scalar-kinds transition)
    (return-from reset-window-aggregates (reset-scalar-window-states transition)))
  (close-aggregate-transition-states (window-transition-states transition))
  (setf (window-transition-states transition) (make-aggregate-transition-states aggregates)
        (window-transition-origins transition)
        (and *datum-origin-capture* (make-array (length aggregates) :initial-element nil))))

(defun advance-window-transition (transition aggregates environment partition-key peer-key
                                  &optional restart-frame)
  "Advance ranking state and reset aggregate state when a new frame begins.
A NIL peer key omits rank tracking for the whole stage. An empty vector
still denotes a single peer group for RANK and DENSE_RANK."
  (let* ((position (window-transition-position transition))
         (same-partition (and (plusp position)
                              (window-key-equal-p partition-key (window-transition-partition-key transition))))
         (same-peer (and peer-key same-partition
                         (window-key-equal-p peer-key (window-transition-peer-key transition)))))
    (when (or (not same-partition)
              (eq restart-frame :rows)
              (and (eq restart-frame :range) (not same-peer)))
      (when aggregates (reset-window-aggregates transition aggregates)))
    (unless same-partition
      (setf (window-transition-position transition) 0
            (window-transition-rank transition) 1
            (window-transition-dense transition) 1
            (window-transition-partition-key transition) (copy-query-datum partition-key)))
    (let ((position (incf (window-transition-position transition))))
      (when (and peer-key (> position 1))
        (destructuring-bind (rank dense)
            (window-rank-step position (window-transition-rank transition)
                              (window-transition-dense transition) same-peer)
          (setf (window-transition-rank transition) rank
                (window-transition-dense transition) dense))))
    (when peer-key
      (setf (window-transition-peer-key transition) (copy-query-datum peer-key)))
    (when aggregates (step-window-aggregates transition aggregates environment))
    (values (window-transition-position transition)
            (window-transition-rank transition) (window-transition-dense transition))))
