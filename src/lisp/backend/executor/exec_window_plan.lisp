;;;; Group window functions into stages and propagate their sort order.

(in-package #:pg)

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
