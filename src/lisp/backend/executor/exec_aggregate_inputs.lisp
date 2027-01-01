;;;; Bind scalar and ordered aggregate arguments and fill their input rows.

(in-package #:pg)

(declaim (inline aggregate-filter-passes-p))

(defun aggregate-filter-passes-p (filter environment)
  "An absent FILTER admits the row. A predicate must return SQL TRUE."
  (or (null filter) (eq t (eval-expr filter environment))))

(defun bind-integer-minmax (expression bind-child)
  "Resolve syntax-only GREATEST and LEAST through their common-type descriptor.
As in EEOP_MINMAX, fill private argument slots before comparing."
  (let ((builtin (unless (getf (cdddr expression) :routine-signature)
                   (find-scalar-builtin-signature (second expression) '(:common-type)))))
    (when (and builtin (eq :syntax-only (scalar-builtin-implicit-arguments-p builtin)))
      (let* ((arguments (third expression))
             (readers (mapcar bind-child arguments))
             (values (make-list (length arguments))))
        (when (every #'identity readers)
          (lambda (row)
            (loop for reader in readers for slot on values
                  do (setf (car slot) (funcall reader row)))
            (eval-scalar-builtin builtin values (first arguments) expression)))))))

(defun bind-integer-aggregate-expression (expression &optional window-input-p)
  "Bind short-circuit conditions and checked integer operations for a row.
Ordered keys keep their restricted scalar operators. Window inputs can
also use native calls, simple CASE, COALESCE and integer extrema.
Decline the entire expression if a child needs the general evaluator."
  (when (member (expr-type expression) '(:int2 :int4 :int8 :bool))
    (flet ((bind-child (child) (bind-integer-aggregate-expression child window-input-p)))
      (cond
        ((simple-scalar-expression-p expression t (if window-input-p :native-integer-calls t))
         (bind-simple-scalar-expression expression :row))
        ((member (first expression) '(:and :or))
         (bind-row-boolean-operation (first expression) (bind-child (second expression))
                                     (bind-child (third expression))))
        ((eq (first expression) :not)
         (let ((read-value (bind-child (second expression))))
           (when read-value
             (lambda (row) (sql-3val-not (funcall read-value row))))))
        ((eq (first expression) :case)
         (let ((otherwise (bind-child (third expression)))
               (branches (loop for (condition then) in (second expression)
                               collect (cons (bind-child condition) (bind-child then)))))
           (when (and otherwise (every (lambda (branch) (and (car branch) (cdr branch))) branches))
             (lambda (row)
               (loop for (condition . value) in branches
                     when (eq (funcall condition row) t) return (funcall value row)
                       finally (return (funcall otherwise row)))))))
        (window-input-p
         (case (first expression)
           (:simple-case
            (let ((read-test (bind-child (second expression)))
                  (read-case (bind-child (third expression))))
              (when (and read-test read-case)
                (lambda (row)
                  (let ((*simple-case-value* (funcall read-test row)))
                    (funcall read-case row))))))
           (:coalesce
            (let ((readers (mapcar #'bind-child (second expression))))
              (when (every #'identity readers)
                (lambda (row)
                  (dolist (read readers +null+)
                    (let ((value (funcall read row)))
                      (unless (eq value +null+) (return value))))))))
           (:func (bind-integer-minmax expression #'bind-child))))))))
(defun bind-aggregate-order-readers (descriptors)
  "Align readers with descriptors and keys. NIL entries use ordinary evaluation."
  (let ((readers nil))
    (loop for descriptor in descriptors for descriptor-index from 0
          for sort = (getf descriptor :aggregate-sort)
          unless (getf sort :scalar-input-p)
            do (loop with keys = (getf sort :order-inputs)
                     with key-readers
                     for key in keys for key-index from 0
                     for reader = (bind-integer-aggregate-expression key)
                     when reader
                       do (unless key-readers
                            (unless readers
                              (setf readers (make-array (length descriptors) :initial-element nil)))
                            (setf key-readers (make-array (length keys) :initial-element nil)
                                  (svref readers descriptor-index) key-readers))
                          (setf (svref key-readers key-index) reader)))
    readers))

(declaim (inline fill-ordered-aggregate-slots))

(defun fill-ordered-aggregate-slots (row start expressions readers environment)
  (loop for expression in expressions for slot from start
        for index from 0
        for reader = (and readers (svref readers index))
        do (setf (svref row slot)
                 (if reader (funcall reader environment)
                     (eval-expr expression environment)))))

(declaim (inline direct-string-aggregate-arguments))

(defun direct-string-aggregate-arguments (input)
  "Return the transition arguments packaged in a synthetic array."
  (when (and (eq (first input) :array)
             (not (getf (cddr input) :multidims)))
    (second input)))

(defun bind-ungrouped-ordered-string-input (descriptors order-readers)
  "Bind the sole ordered STRING_AGG without walking its descriptor per row.
Return a reader that checks FILTER before projecting a fresh row for the sort."
  (when (and (consp descriptors) (null (rest descriptors)))
    (let* ((descriptor (first descriptors))
           (sort (getf descriptor :aggregate-sort))
           (filter (getf descriptor :aggregate-filter))
           (arguments (when (eq (getf descriptor :kind) :string-agg)
                        (direct-string-aggregate-arguments (getf descriptor :input)))))
      (when (and arguments sort (not (getf sort :scalar-input-p)))
        (let* ((argument-readers
                 (mapcar (lambda (expression)
                           (case (first expression)
                             ((:col :const)
                              (bind-simple-scalar-expression expression :row))
                             (otherwise
                              (lambda (row) (eval-expr expression row)))))
                         arguments))
               (keys (getf sort :order-inputs))
               (key-readers (when order-readers (svref order-readers 0)))
               (argument-count (length arguments))
               (row-width (+ argument-count (length keys))))
          (lambda (environment)
            (if (aggregate-filter-passes-p filter environment)
                (let ((row (make-array row-width)))
                  (loop for reader in argument-readers for slot from 0
                        do (setf (svref row slot) (funcall reader environment)))
                  (fill-ordered-aggregate-slots row argument-count keys key-readers environment)
                  row)
                :aggregate-filter-rejected)))))))

(defun aggregate-input-row (environment group-keys descriptors &optional scratch order-readers)
  "Evaluate inputs once before transition or spill.
SCRATCH is an initialized value vector for immediate consumption without sorting.
ORDER-READERS aligns optional key callbacks with DESCRIPTORS.
A rejected FILTER uses an internal keyword that survives spill. SQL NULL
remains a real input to non-strict aggregates such as ARRAY_AGG."
  (let* ((group-width (length group-keys))
         (width (+ group-width (length descriptors)))
         (values (or scratch (make-array width :initial-element +null+)))
         (origins (and *datum-origin-capture* (make-array width :initial-element nil))))
    (flet ((evaluate-input (expression i)
             (when expression
               (if origins
                   (multiple-value-bind (value origin)
                       (eval-expr-with-origin expression environment *query-row-origins*)
                     (setf (aref values i) value (aref origins i) origin))
                   (setf (aref values i) (eval-expr expression environment))))))
      (loop for expression in group-keys for i from 0 do (evaluate-input expression i))
      ;; As in ExecBuildAggTrans, finish one transition's inputs before
      ;; evaluating the next transition's arguments.
      (loop for descriptor in descriptors for i from group-width
            for readers = (when order-readers (svref order-readers (- i group-width)))
            for sort = (getf descriptor :aggregate-sort)
            for input = (getf descriptor :input)
            for filter = (getf descriptor :aggregate-filter)
            if (not (aggregate-filter-passes-p filter environment))
              do (setf (aref values i) :aggregate-filter-rejected)
            else
              do (when (eq (aref values i) :aggregate-filter-rejected)
                   (setf (aref values i) +null+))
                 (cond
                   ((getf sort :scalar-input-p)
                    (evaluate-input input i))
                   (sort
                    (let* ((string-agg-p (eq (getf descriptor :kind) :string-agg))
                           (direct-arguments
                             (when (and (not origins) string-agg-p)
                               (direct-string-aggregate-arguments input))))
                      (unless direct-arguments (evaluate-input input i))
                      (let* ((value (aref values i))
                             (arguments (when (and string-agg-p (not direct-arguments))
                                          (sql-array-elements value)))
                             (argument-count (if string-agg-p
                                                 (length (or direct-arguments arguments))
                                                 1))
                             (keys (getf sort :order-inputs))
                             (row (make-array (+ argument-count (length keys)))))
                        ;; The synthetic array only packages transition arguments.
                        ;; Evaluate them directly into the sort row before its extra keys.
                        (cond (direct-arguments
                               (fill-ordered-aggregate-slots row 0 direct-arguments nil environment))
                              (arguments (replace row arguments))
                              (t (setf (aref row 0) value)))
                        (fill-ordered-aggregate-slots row argument-count keys readers environment)
                        (setf (aref values i) row))))
                   ((and scratch (not origins) (eq (getf descriptor :kind) :string-agg)
                         (eq (first input) :array))
                    ;; Reuse the argument pair until the next pull.
                    (let* ((arguments (second input))
                           (pair (if (simple-vector-p (aref values i))
                                     (aref values i)
                                     (setf (aref values i) (make-array 2)))))
                      (setf (svref pair 0) (eval-expr (first arguments) environment)
                            (svref pair 1) (eval-expr (second arguments) environment))))
                   (t (evaluate-input input i)))))
    (values values origins)))
