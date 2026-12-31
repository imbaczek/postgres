;;;; Eligibility of repeated integer row mutations for page batching.

(in-package #:pg)

(defun batch-integer-qualification-p (where)
  "Recognize qualifications that can be evaluated ahead of earlier row writes.
A later qualification must never raise an error ahead of an earlier row conflict.
On success also return its last required zero-based column, or -1 for none."
  (let ((last-slot -1))
    (labels ((integer-width (form)
               (case (expr-type form) (:int2 16) (:int4 32) (:int8 64)))
             (literal-integer (form)
               (let ((width (integer-width form)))
                 (when width
                   (case (first form)
                     (:const (and (integerp (second form)) (second form)))
                     (:cast
                      (let ((value (literal-integer (second form))))
                        (when (and value (< (integer-length value) width))
                          value)))))))
             (integer-operand-p (form)
               (let ((width (integer-width form)))
                 (when width
                   (case (first form)
                     (:col (setf last-slot (max last-slot (1- (second form)))))
                     (:const (literal-integer form))
                     (:cast
                      (let ((operand (second form)))
                        (or (literal-integer form)
                            (and (integer-operand-p operand)
                                 (<= (integer-width operand) width)))))
                     (:binop
                      (and (equal (second form) "%")
                           (integer-operand-p (third form))
                           (let ((divisor (literal-integer (fourth form))))
                             (and divisor (plusp divisor)))))))))
             (predicate-p (form)
               (case (first form)
                 ((:bool :const)
                  (and (eq (expr-type form) :bool)
                       (member (second form) (list t nil +null+))))
                 ((:and :or)
                  (and (predicate-p (second form)) (predicate-p (third form))))
                 (:not (predicate-p (second form)))
                 (:binop
                  (and (member (second form) '("=" "<>" "<" "<=" ">" ">=") :test #'equal)
                       (integer-operand-p (third form)) (integer-operand-p (fourth form)))))))
      (values (or (null where) (predicate-p where)) last-slot))))
(defconstant +dml-page-batch-size+ 64)

(defun batch-integer-update-assignment-p (assignment)
  "Only speculate built-in integer expressions with no statement-visible effects.
Arithmetic and narrowing can still fail, requiring scalar replay in row order."
  (labels ((safe-p (form)
             (and (consp form) (member (expr-type form) '(:int2 :int4 :int8))
                  (case (first form)
                    ((:col :const) t)
                    (:cast (safe-p (second form)))
                    (:binop (and (member (second form) '("+" "-" "*") :test #'equal)
                                 (safe-p (third form)) (safe-p (fourth form))))))))
    (let ((expression (cdr assignment)))
      (and (member (pg-column-type (car assignment)) '(:int2 :int4 :int8))
           (consp expression) (eq (first expression) :assignment)
           (safe-p (second expression))))))
