;;;; exec_window.lisp -- spillable prefix and whole-partition WindowAgg stages.
(in-package #:pg)

(defun window-rank-step (row-position prior-rank prior-dense peer)
  (if peer (list prior-rank prior-dense) (list row-position (1+ prior-dense))))

(defun window-distribution-function-p (descriptor)
  (member (getf descriptor :kind) '(:percent-rank :cume-dist :ntile)))

(defun window-specification-key (descriptor &optional (frame (getf descriptor :frame)) offsets)
  (subquery-semantic-key (list (getf descriptor :partition) (getf descriptor :order) frame offsets)))

(defun window-invariant-sort-key-p (expression)
  "Classify a key without rescanning its arguments under each enclosing call."
  (labels ((invariant-p (node inside-call-p)
             (case (first node)
               ((:const :bool) t)
               (:outer-ref
                (or (not inside-call-p) (not (analyzed-expression-volatile-p node))))
               (:subplan
                (let ((descriptor (second node)))
                  (and (not inside-call-p)
                       (sql-subplan-plan descriptor)
                       (member (sql-subplan-kind descriptor) '(:scalar :exists :array))
                       (not (member 1 (sql-subplan-depths descriptor))))))
               (:binop (and (invariant-p (third node) inside-call-p)
                            (invariant-p (fourth node) inside-call-p)))
               (:unary (invariant-p (third node) inside-call-p))
               (:cast (invariant-p (second node) inside-call-p))
               (:func (and (not (analyzed-function-volatile-p node))
                           (loop for argument in (third node) always (invariant-p argument t))))
               (otherwise nil))))
    (invariant-p expression nil)))

(defun normalize-window-plan-stages (stages)
  "Use the ROWS prefix supported by C's frame-independent window routines.
Merge with an existing stage only when its keys and retained offset expressions match."
  (let ((prefix '(:rows :current)))
    (dolist (stage stages)
      (let ((functions (getf stage :functions))
            (frame (getf stage :frame)))
        (when (and functions (not (equal frame prefix))
                   (every (lambda (function)
                            (or (window-distribution-function-p function)
                                (member (getf function :kind) '(:row-number :rank :dense-rank))))
                          functions))
          (let* ((offsets (when (eq (first frame) :range-offset)
                            (mapcar (lambda (bound) (when (consp bound) (second bound)))
                                    (list (second frame) (third frame)))))
                 (key (window-specification-key stage prefix offsets))
                 (target (find-if (lambda (other)
                                    (and (not (eq other stage)) (getf other :functions)
                                         (equal key (getf other :key))))
                                  stages)))
            (if target
                (setf (getf target :functions) (append (getf target :functions) functions)
                      (getf stage :functions) nil)
                (setf (getf stage :frame) prefix (getf stage :key) key))))))
    (remove-if-not (lambda (stage) (getf stage :functions)) stages)))

(defvar *fold-window-frame-offsets-p* t
  "Defer constant frame offset folding when constructing extended Parse metadata.")

(defun fold-window-frame-offsets (frame)
  "Fold immutable offset arithmetic in the plan while retaining the original view syntax."
  (if (and *fold-window-frame-offsets-p* (eq (first frame) :range-offset))
      (flet ((fold-bound (bound)
               (if (consp bound)
                   (list (first bound) (fold-window-key-constant (second bound) t))
                   bound)))
        (let* ((start (fold-bound (third frame)))
               (end (fold-bound (second frame))))
          (list* :range-offset end start (cdddr frame))))
      frame))

(defun window-plan-stages (prepared)
  ;; Share stages by specification; function slots remain independently assigned.
  ;; Omit sorting only when every key is fixed within the query invocation.
  (let ((stages nil)
        (width (+ (getf prepared :window-input-width 0) (length (getf prepared :windows))))
        (base-width (- (getf prepared :window-input-width 0) (length (getf prepared :window-keys)))))
    (loop for descriptor in (getf prepared :windows) for index from 0
          for key = (window-specification-key descriptor)
          for clause-index = (getf descriptor :named-clause-index)
          for parent = (getf descriptor :window-parent)
          for stage = (find-if (lambda (stage)
                                 (and (eql clause-index (getf stage :named-clause-index))
                                      (equal parent (getf stage :window-parent))
                                      (equal key (getf stage :key))))
                               stages)
          do (unless stage
               (setf stage (list :key key :named-clause-index clause-index :window-parent parent
                                 :width width :partition (getf descriptor :partition)
                                 :order (getf descriptor :order) :frame (getf descriptor :frame)
                                 :sort-required
                                 (some (lambda (expression)
                                         (let ((raw (nth (- (second expression) base-width 1)
                                                         (getf prepared :window-keys))))
                                           (not (window-invariant-sort-key-p raw))))
                                       (append (getf descriptor :partition)
                                               (mapcar #'car (getf descriptor :order))))
                                 :functions nil))
               (push stage stages))
             (push (append (list :slot (+ (getf prepared :window-input-width) index))
                           descriptor)
                   (getf stage :functions)))
    (setf stages (stable-sort (nreverse stages) #'<
                              :key (lambda (stage) (or (getf stage :named-clause-index) most-positive-fixnum))))
    ;; C preprocesses named declarations even when no function uses them.
    (dolist (declaration (getf prepared :named-windows))
      (fold-window-frame-offsets (getf declaration :frame)))
    (dolist (stage stages)
      (setf (getf stage :functions) (nreverse (getf stage :functions))
            (getf stage :frame) (fold-window-frame-offsets (getf stage :frame))
            (getf stage :key) (window-specification-key stage)))
    (setf stages (normalize-window-plan-stages stages))
    ;; Adjacent stages preserve row order. Match only after frame normalization,
    ;; which can merge stages and remove an intervening sort.
    (loop for tail on stages
          for next = (second tail)
          when (getf next :sort-required)
            do (let* ((order (window-stage-order next))
                      (prefix (window-stage-order-prefix-length (first tail) order)))
                 (cond ((= prefix (length order)) (setf (getf (second tail) :presorted) t))
                       ;; A whole-stage sort can reuse its resident index for replay.
                       ;; Trade that for early output only under direct LIMIT demand.
                       ((and (plusp prefix) (null (cddr tail))
                             (typep (getf prepared :limit) '(integer 1))
                             (not (or (getf prepared :distinct) (getf prepared :offset)
                                      (getf prepared :with-ties-p) (getf prepared :set-functions)))
                             (or (null (getf prepared :order))
                                 (window-stage-satisfies-order-p next (getf prepared :order)
                                                                 (getf prepared :targets))))
                        (setf (getf (second tail) :presorted-prefix) prefix)))))
    stages))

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
                      (setf (aref values i) (copy-query-sort-value value))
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
              (otherwise (prog1 (copy-query-sort-value (aref results aggregate-index))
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
                                        (t (lambda (row) (copy-query-sort-value (eval-expr input row)))))))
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
               ((:min :max) (setf (svref states index) +null+))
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
            (window-transition-partition-key transition) (copy-query-sort-value partition-key)))
    (let ((position (incf (window-transition-position transition))))
      (when (and peer-key (> position 1))
        (destructuring-bind (rank dense)
            (window-rank-step position (window-transition-rank transition)
                              (window-transition-dense transition) same-peer)
          (setf (window-transition-rank transition) rank
                (window-transition-dense transition) dense))))
    (when peer-key
      (setf (window-transition-peer-key transition) (copy-query-sort-value peer-key)))
    (when aggregates (step-window-aggregates transition aggregates environment))
    (values (window-transition-position transition)
            (window-transition-rank transition) (window-transition-dense transition))))
