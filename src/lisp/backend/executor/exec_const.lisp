;;;; Literal expressions and constant folding for query preparation and planning.

(in-package #:pg)

(defun literal-operator-expression-p (expression &optional immutable-p)
  "Recognize literal operators and casts in window keys and plan quals.
The broader HAVING check admits calls and subexpressions such as CASE.
Window frame offsets also need the stricter IMMUTABLE-P cast and arithmetic checks."
  (and (consp expression)
       (case (first expression)
         ((:const :bool) t)
         (:binop
          (let ((left (third expression)) (right (fourth expression))
                                          (numeric-types '(:int2 :int4 :int8 :float4 :float8 :numeric)))
            (and (or (not immutable-p)
                     (and (member (expr-type left) numeric-types)
                          (member (expr-type right) numeric-types)))
                 (literal-operator-expression-p left immutable-p)
                 (literal-operator-expression-p right immutable-p))))
         (:unary (literal-operator-expression-p (third expression) immutable-p))
         (:cast
          (let ((source (second expression)))
            (and (or (not immutable-p)
                     (immutable-sql-cast-p (expr-type source) (expr-type expression)))
                 (literal-operator-expression-p source immutable-p))))
         (otherwise nil))))

(defvar *select-analysis-only-p* nil
  "Suppress planning work done during SELECT analysis when the caller will reject execution.")

(defun fold-window-key-constant (expression &optional immutable-p)
  (if (and (not *select-analysis-only-p*)
           (not *cte-definition-analysis-p*)
           (literal-operator-expression-p expression immutable-p))
      (inherit-expression-collation
       (list :const (eval-expr expression #()) :type (expr-type expression)
             :typmod (expr-typmod expression))
       (list expression))
      expression))

(defun having-immutable-function-p (name)
  "Determine whether every signature can be folded in a constant gate."
  (eq (scalar-builtin-family-volatility name) :immutable))

(defun immutable-literal-expression-p (expression)
  "Recognize literal-only expressions with immutable operators and functions."
  (and (consp expression)
       (case (first expression)
         ((:const :bool :scalar-array-const) t)
         ((:binop :any :all :unary :cast :not :is-null :is-bool :is-json :join-relabel
           :and :or :concat :array-length :join-coalesce)
          (every (lambda (position) (immutable-literal-expression-p (nth position expression)))
                 (local-expression-operand-shape (first expression))))
         ((:array :coalesce)
          (every #'immutable-literal-expression-p (second expression)))
         (:case
             (not (some-analyzed-case-operand
                   (lambda (operand) (not (immutable-literal-expression-p operand)))
                   expression)))
         ((:array-subscript :array-slice) nil)
         (:in
          (not (some-analyzed-in-operand
                (lambda (operand) (not (immutable-literal-expression-p operand)))
                expression)))
         (:func
          (and (not (getf (cdddr expression) :routine-oid))
               (having-immutable-function-p (second expression))
               (every #'immutable-literal-expression-p (third expression))))
         (otherwise nil))))

(defun having-gate-skeleton (expression)
  ;; Retain only the immutable expression structure needed for gate folding.
  ;; Opaque leaves own no Vars, scopes or subplan descriptors. Function argument
  ;; skeletons retain constant errors without ever invoking a nonimmutable call.
  (when (immutable-literal-expression-p expression)
    (return-from having-gate-skeleton (copy-tree expression)))
  (case (first expression)
    ((:and :or :concat :array-length :join-coalesce :binop :any :all
      :unary :not :is-null :is-bool :is-json :cast :join-relabel :case)
     (map-local-expression-operands #'having-gate-skeleton expression))
    ((:array :coalesce)
     (let ((copy (copy-list expression)))
       (setf (second copy) (mapcar #'having-gate-skeleton (second expression)))
       copy))
    ((:array-slice :array-subscript)
     (map-analyzed-array-access-operands #'having-gate-skeleton expression))
    (:in (map-analyzed-in-operands #'having-gate-skeleton expression))
    (:func
     (if (and (not (getf (cdddr expression) :routine-oid))
              (having-immutable-function-p (second expression)))
         (let ((copy (copy-list expression)))
           (setf (third copy) (mapcar #'having-gate-skeleton (third expression)))
           copy)
         (list :having-opaque (mapcar #'having-gate-skeleton (third expression)))))
    (otherwise '(:having-opaque))))

(defun having-gate-value (expression)
  ;; Return VALUE, KNOWN-P.  Unknown leaves never enter EVAL-EXPR.  Boolean
  ;; absorption can nevertheless establish a constant around an opaque call.
  (when (immutable-literal-expression-p expression)
    (return-from having-gate-value (values (eval-expr expression #()) t)))
  (labels ((constant (value source)
             (list :const value :type (expr-type source) :typmod (expr-typmod source)))
           (fold-operands (mapper)
             (let ((all-known-p t))
               (flet ((fold (operand)
                        (multiple-value-bind (value known) (having-gate-value operand)
                          (if known (constant value operand)
                              (progn (setf all-known-p nil) operand)))))
                 (let ((copy (funcall mapper #'fold expression)))
                   (if all-known-p (values (eval-expr copy #()) t) (values nil nil)))))))
    (case (first expression)
      (:having-opaque
       (dolist (argument (second expression)) (having-gate-value argument))
       (values nil nil))
      ((:and :or)
       (let ((and-p (eq (first expression) :and)))
         (multiple-value-bind (left left-known) (having-gate-value (second expression))
           (when (and left-known (if and-p (null left) (eq left t)))
             (return-from having-gate-value (values left t)))
           (multiple-value-bind (right right-known) (having-gate-value (third expression))
             (cond
               ((and right-known (if and-p (null right) (eq right t)))
                (values right t))
               ((and left-known right-known)
                (values (if and-p (sql-3val-and left right) (sql-3val-or left right)) t))
               (t (values nil nil)))))))
      (:coalesce
       (let ((unknown-p nil))
         (dolist (argument (second expression) (if unknown-p (values nil nil) (values +null+ t)))
           (multiple-value-bind (value known) (having-gate-value argument)
             (cond ((not known) (setf unknown-p t))
                   ((not (eq value +null+))
                    (return-from having-gate-value
                      (if unknown-p (values nil nil) (values value t)))))))))
      (:case
          (let ((unknown-p nil))
            (dolist (branch (second expression))
              (multiple-value-bind (condition known) (having-gate-value (first branch))
                (cond
                  ((not known)
                   (setf unknown-p t)
                   (having-gate-value (second branch)))
                  ((true-p condition)
                   (multiple-value-bind (value value-known) (having-gate-value (second branch))
                     (return-from having-gate-value
                       (if unknown-p (values nil nil) (values value value-known))))))))
            (multiple-value-bind (value known) (having-gate-value (third expression))
              (if unknown-p (values nil nil) (values value known)))))
      ((:not :is-null :is-bool :is-json :cast :join-relabel :unary :binop :any :all
        :concat :array-length :join-coalesce :in)
       (fold-operands #'map-local-expression-operands))
      ((:array-slice :array-subscript)
       (fold-operands #'map-analyzed-array-access-operands))
      ((:array :func)
       (fold-operands
        (lambda (fold form)
          (map-local-expression-operands (lambda (arguments) (mapcar fold arguments)) form))))
      (otherwise (values nil nil)))))

(defun having-input-gate (clauses)
  ;; Keep original WHERE and HAVING preprocessing separate after pushdown.
  ;; Fold skeletons only for queries selected for planning, preserving unused
  ;; WITH definitions.  FALSE stops an AND list; NULL does not.  The second
  ;; value identifies a qualification whose every clause folds to TRUE.
  (let ((gate nil) (all-true-p t))
    (dolist (clause clauses (values gate all-true-p))
      (multiple-value-bind (value known) (having-gate-value clause)
        (unless (and known (true-p value)) (setf all-true-p nil))
        (when (and known (not (true-p value)))
          (setf gate (list :const value :type :bool :typmod -1))
          (unless (eq value +null+)
            (return-from having-input-gate (values gate nil))))))))
