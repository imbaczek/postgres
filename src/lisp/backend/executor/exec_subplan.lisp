;;;; exec_subplan.lisp -- planned expression subqueries within one statement.
(in-package #:pg)

;; Scalar, EXISTS and ARRAY results can be cached at the frame owning their
;; dependencies.  A depth-one dependency has no reusable owner cache here;
;; worktable-dependent results are additionally scoped to its generation.
(defun subquery-cache-for (descriptor)
  "Return the dependency owner's cache, additionally scoped by worktable generation."
  (when (member (sql-subplan-kind descriptor) '(:scalar :exists :array :multi-assignment))
    (let* ((depths (sql-subplan-depths descriptor))
           (owner (cond ((null depths) (query-subquery-cache))
                        ((member 1 depths) nil)
                        (t (cdr (nth (- (first depths) 2) *subquery-outer-frames*)))))
           (generation (prepared-query-worktable-cache (sql-subplan-prepared descriptor))))
      (if (and owner generation) (recursive-cte-parameter-cache owner generation) owner))))

(defun subquery-quantified-step (kind accumulated value)
  (ecase kind
    (:any (sql-3val-or accumulated value))
    (:all (sql-3val-and accumulated value))))

(defstruct scalar-subquery-cache-value value origin)

(defvar *multi-assignment-row-results* nil)

(defun eval-sublink-result (expression environment)
  "Read one field from the result shared by a row assignment's destinations."
  (let ((descriptor (second expression))
        (index (getf (cddr expression) :output-index)))
    (if index
        (let ((row (or (cdr (assoc descriptor *multi-assignment-row-results*))
                       (let ((value (eval-subquery-expression descriptor environment)))
                         (push (cons descriptor value) *multi-assignment-row-results*)
                         value))))
          (if (eq row +null+) +null+ (aref row index)))
        (eval-subquery-expression descriptor environment))))

(defun eval-subquery-expression (descriptor environment)
  (let* ((cache (subquery-cache-for descriptor))
         (key (and cache descriptor)))
    (when key
      (multiple-value-bind (value found) (gethash key cache)
        (when found
          (return-from eval-subquery-expression
            (if (scalar-subquery-cache-value-p value)
                (values (scalar-subquery-cache-value-value value)
                        (copy-owned-datum-origin (scalar-subquery-cache-value-origin value)))
                (values value nil))))))
    (let* ((kind (sql-subplan-kind descriptor))
           (plan (sql-subplan-plan descriptor))
           (registered (subquery-registered-relations plan))
           (caller-frames *subquery-outer-frames*)
           (caller-presence *query-row-presence*)
           (frame (make-subquery-parameter-frame environment :copy-p t))
           (found nil)
           (origin nil)
           (result (case kind (:all t) ((:scalar :multi-assignment) +null+) (t nil)))
           (array (when (eq kind :array) (make-array 0 :adjustable t :fill-pointer 0))))
      (reconcile-query-plan-access-paths plan registered)
      (let ((*subquery-outer-frames* (cons frame caller-frames))
            (*datum-origin-capture* (and *datum-origin-capture* (eq kind :scalar)
                                         (simple-datum-origin-plan-p (query-plan-physical plan) registered)))
            (*query-row-origins* nil)
            (*query-row-presence* nil))
        (unwind-protect
             (map-query-plan-rows
              plan registered
              (lambda (row)
                (check-for-interrupts)
                (case kind
                  (:exists (setf result t) :stop)
                  ((:scalar :multi-assignment)
                   (when found (ereport "21000" "more than one row returned by a subquery used as an expression"))
                   (setf found t
                         result (if (eq kind :scalar)
                                    (copy-query-datum (aref (car row) 0))
                                    (map 'simple-vector #'copy-query-datum (car row)))
                         origin (and *datum-origin-capture* *query-row-origins*
                                     (copy-owned-datum-origin (aref *query-row-origins* 0))))
                   nil)
                  (:array (vector-push-extend (copy-query-datum (aref (car row) 0)) array) nil)
                  ((:any :all)
                   (let* ((*subquery-outer-frames* caller-frames)
                          (*query-row-presence* caller-presence)
                          (*subquery-output-value* (aref (car row) 0))
                          (value (eval-expr (sql-subplan-test descriptor) environment)))
                     (setf result (subquery-quantified-step kind result value))
                     (when (if (eq kind :any) (eq result t) (null result)) :stop))))))
          (close-cte-frame-cache (cdr frame))))
      (when array
        (let ((elements (coerce array 'simple-vector)))
          (setf result (make-sql-array
                        :element-type-id (getf (first (getf (sql-subplan-prepared descriptor) :targets)) :type)
                        :elements elements
                        :dimensions (and (plusp (length elements)) (list (length elements)))
                        :lower-bounds (and (plusp (length elements)) (list 1))))))
      (when key
        (setf (gethash key cache)
              (if (eq kind :scalar)
                  (make-scalar-subquery-cache-value :value result :origin origin)
                  result)))
      (values result (copy-owned-datum-origin origin)))))
