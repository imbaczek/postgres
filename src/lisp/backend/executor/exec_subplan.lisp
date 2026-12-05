;;;; exec_subplan.lisp -- planned expression subqueries within one statement.
(in-package #:pg)

(defun simplify-exists-prepared-query (prepared)
  ;; Drop output work only when it cannot alter whether EXISTS returns a row.
  ;; HAVING can reject even the implicit global group, so preserve its plan.
  (when (and (not (getf prepared :set-operation))
             (not (getf prepared :ctes))
             (not (getf prepared :has-having))
             (zerop (getf prepared :aggregate-count 0))
             (not (getf prepared :set-functions))
             (not (getf prepared :windows))
             (not (getf prepared :offset))
             (or (null (getf prepared :limit))
                 (and (integerp (getf prepared :limit))
                      (<= 1 (getf prepared :limit) +int8-max+))))
    (setf (getf prepared :targets) nil
          (getf prepared :order) nil
          (getf prepared :distinct) nil
          (getf prepared :distinct-on-indices) nil
          (getf prepared :explicit-order-count) nil
          (getf prepared :group-keys) nil
          (getf prepared :aggregate-p) nil
          (getf prepared :limit) nil
          (getf prepared :with-ties-p) nil))
  prepared)

(defun plan-expression-subqueries (prepared)
  "Plan subqueries in this query's own expressions. SELECT arms plan their own."
  (let ((descriptors nil))
    (labels ((visit (form walk)
               (case (first form)
                 (:outer-ref (values nil t))
                 (:subplan
                  (let ((descriptor (second form)))
                    (funcall walk (sql-subplan-test descriptor))
                    (pushnew descriptor descriptors :test #'eq))
                  (values nil t))))
             (expression (form)
               (some-local-plan-expression #'visit form)))
      (declare (dynamic-extent #'visit #'expression))
      (visit-prepared-query-local-expressions #'expression prepared))
    (setf (getf prepared :sublinks) (nreverse descriptors)))
  (dolist (descriptor (getf prepared :sublinks))
    (let ((child (sql-subplan-prepared descriptor)))
      (when (eq (sql-subplan-kind descriptor) :exists)
        (simplify-exists-prepared-query child))
      (setf (sql-subplan-plan descriptor) (plan-prepared-select child)
            (sql-subplan-depths descriptor) (prepared-query-outer-depths child))))
  prepared)

(defun expression-subquery-relations (prepared)
  (mapcan (lambda (descriptor)
            (copy-list (getf (query-plan-prepared (sql-subplan-plan descriptor)) :relations)))
          (getf prepared :sublinks)))

(defun query-plan-expression-subplans (plan)
  "Collect descriptors in physical execution expressions in discovery order."
  (let ((descriptors nil))
    (some-local-plan-expression
     (lambda (form walk)
       (declare (ignore walk))
       (when (subquery-expression-p form)
         (let ((descriptor (second form)))
           (if (and (sql-subplan-p descriptor)
                    (not (member descriptor descriptors :test #'eq)))
               (progn (push descriptor descriptors) nil)
               (values nil t)))))
     (query-plan-physical plan))
    (nreverse descriptors)))

(defun reset-query-plan-tree-instrumentation (plan &optional (seen (make-hash-table :test #'eq)))
  (unless (gethash plan seen)
    (setf (gethash plan seen) t)
    (reset-query-plan-instrumentation (query-plan-metadata plan))
    (dolist (reference (query-plan-cte-reference-plans plan))
      (reset-query-plan-tree-instrumentation reference seen))
    (dolist (definition (query-plan-cte-definitions plan))
      (reset-query-plan-tree-instrumentation (sql-cte-plan definition) seen))
    (dolist (descriptor (query-plan-expression-subplans plan))
      (reset-query-plan-tree-instrumentation (sql-subplan-plan descriptor) seen))))

(defun subquery-registered-relations (plan)
  (mapcar
   (lambda (relation)
     (or (find (getf relation :registration-id) *subquery-registered-relations*
               :key (lambda (candidate) (getf candidate :registration-id)) :test #'eq)
         (error "Subquery relation was not registered by its statement")))
   (getf (query-plan-prepared plan) :relations)))

(defun copy-subquery-value (value)
  "Keep the complete SQL value, including composite field metadata."
  (copy-query-sort-value value))

;; Scalar, EXISTS and ARRAY results can be cached at the frame owning their
;; dependencies.  A depth-one dependency has no reusable owner cache here;
;; worktable-dependent results are additionally scoped to its generation.
(defun subquery-cache-for (descriptor)
  "Return the dependency owner's cache, additionally scoped by worktable generation."
  (when (member (sql-subplan-kind descriptor) '(:scalar :exists :array :multi-assignment))
    (let* ((depths (sql-subplan-depths descriptor))
           (owner (cond ((null depths) *subquery-result-cache*)
                        ((member 1 depths) nil)
                        (t (cdr (nth (- (first depths) 2) *subquery-outer-frames*)))))
           (generation (prepared-query-worktable-cache (sql-subplan-prepared descriptor))))
      (if (and owner generation) (recursive-cte-parameter-cache owner generation) owner))))

(defun subquery-quantified-step (kind accumulated value)
  (ecase kind
    (:any (sql-3val-or accumulated value))
    (:all (sql-3val-and accumulated value))))

(defstruct scalar-subquery-cache-value value origin)

(defun copy-owned-datum-origin (origin)
  (when origin
    (aref (datum-origins-from-spill (datum-origins-for-spill (vector origin))) 0)))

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
                                    (copy-subquery-value (aref (car row) 0))
                                    (map 'simple-vector #'copy-subquery-value (car row)))
                         origin (and *datum-origin-capture* *query-row-origins*
                                     (copy-owned-datum-origin (aref *query-row-origins* 0))))
                   nil)
                  (:array (vector-push-extend (copy-subquery-value (aref (car row) 0)) array) nil)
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
