;;;; Checked scalar expressions shared by scans, joins, projections and routine bodies.

(in-package #:pg)

(defun integer-comparison-predicate (operator &optional reversed-p)
  "Map SQL integer comparisons to CL predicates with the column on the left."
  (cond ((string= operator "=") '=)
        ((string= operator "<>") '/=)
        ((string= operator "<") (if reversed-p '> '<))
        ((string= operator ">") (if reversed-p '< '>))
        ((string= operator "<=") (if reversed-p '>= '<=))
        ((string= operator ">=") (if reversed-p '<= '>=))))

(defun simple-scalar-expression-p (expression &optional analyzed-p column-mode)
  "Admit only scalar operations with no name or session-dependent semantics.
A non-NIL COLUMN-MODE admits row slots. :NATIVE-INTEGER-CALLS also
admits exact strict immutable integer calls on analyzed arguments."
  (and (or (not analyzed-p) (member (expr-type expression) '(:int2 :int4 :int8 :text :varchar :bool)))
       (case (first expression)
         ((:const :parameter) t)
         (:column (not analyzed-p))
         (:col column-mode)
         (:case-test (and analyzed-p (eq column-mode :native-integer-calls)))
         (:func
          (and analyzed-p (eq column-mode :native-integer-calls)
               (native-integer-evaluator expression)
               (every (lambda (child) (simple-scalar-expression-p child t column-mode))
                      (third expression))))
         (:unary
          (and (member (second expression) '("+" "-") :test #'string=)
               (or (not analyzed-p) (member (expr-type expression) '(:int2 :int4 :int8)))
               (simple-scalar-expression-p (third expression) analyzed-p column-mode)))
         (:cast
          (and (member (if analyzed-p (expr-type expression) (third expression))
                       '(:int2 :int4 :int8))
               (or (not analyzed-p)
                   (member (expr-type (second expression)) '(:int2 :int4 :int8)))
               (simple-scalar-expression-p (second expression) analyzed-p column-mode)))
         (:binop
          (and (if analyzed-p
                   (let ((type (expr-type expression))
                         (operator (second expression)))
                     (or (and (member type '(:int2 :int4 :int8))
                              (member operator '("+" "-" "*" "/" "%") :test #'string=))
                         (and (eq type :bool)
                              (integer-comparison-predicate operator)
                              (member (expr-type (third expression)) '(:int2 :int4 :int8))
                              (member (expr-type (fourth expression)) '(:int2 :int4 :int8)))))
                   (or (member (second expression) '("+" "-" "*" "/" "%" "||") :test #'string=)
                       (integer-comparison-predicate (second expression))))
               (simple-scalar-expression-p (third expression) analyzed-p column-mode)
               (simple-scalar-expression-p (fourth expression) analyzed-p column-mode)))
         (:concat (and analyzed-p
                       (simple-scalar-expression-p (second expression) t column-mode)
                       (simple-scalar-expression-p (third expression) t column-mode))))))

(defun bind-simple-scalar-expression (expression &optional (argument-layout :list) concat-length-p)
  "Bind callbacks to the validated operators and input layout.
:ROW reads columns from the row and parameters from the current Bind.
For a text concatenation, CONCAT-LENGTH-P also returns a length callback
sharing the compiled operands."
  (labels ((compile-child (child)
             (bind-simple-scalar-expression child argument-layout)))
    (ecase (first expression)
      (:const
       (let ((value (second expression)))
         (lambda (arguments) (declare (ignore arguments)) value)))
      (:col
       (let ((slot (1- (second expression))))
         (lambda (row) (aref row slot))))
      (:parameter
       (let* ((parameter (second expression))
              (slot (1- parameter)))
         (ecase argument-layout
           (:row
            (lambda (row)
              (declare (ignore row))
              (query-parameter-slot parameter *query-parameter-values*)))
           (:scalar
            (unless (zerop slot) (ereport "42P02" "there is no parameter $~a" parameter))
            #'identity)
           (:list
            (lambda (arguments)
              (let ((tail (nthcdr slot arguments)))
                (unless (consp tail) (ereport "42P02" "there is no parameter $~a" parameter))
                (car tail))))
           (:vector (lambda (arguments) (svref arguments slot))))))
      (:case-test (lambda (row) (declare (ignore row)) *simple-case-value*))
      (:func
       (let* ((evaluate (native-integer-evaluator expression))
              (arguments (third expression))
              (left (compile-child (first arguments))))
         (if (rest arguments)
             (let ((right (compile-child (second arguments))))
               (lambda (row)
                 ;; Strict calls still evaluate both arguments before testing NULL.
                 (let ((a (funcall left row)) (b (funcall right row)))
                   (if (or (eq a +null+) (eq b +null+)) +null+ (funcall evaluate a b)))))
             (lambda (row)
               (sql-strict-let ((value (funcall left row))) (funcall evaluate value))))))
      (:unary
       (let ((type (expr-type expression))
             (evaluate (compile-child (third expression))))
         (if (string= (second expression) "+")
             evaluate
             (lambda (arguments)
               (sql-strict-let ((value (funcall evaluate arguments)))
                 (sql-negate-value type value))))))
      (:cast
       (let* ((operand (second expression))
              (source (expr-type operand))
              (target (expr-type expression))
              (typmod (expr-typmod expression))
              (evaluate (compile-child operand)))
         (lambda (arguments)
           (sql-cast-value (funcall evaluate arguments) source target typmod))))
      (:binop
       (let ((operator (second expression))
             (type (expr-type expression))
             (left (third expression))
             (right (fourth expression)))
         ;; Bind direct column pairs like ExecInitExpr's variable steps.
         ;; Share the operator, SQL NULL and overflow rules with computed operands.
         (macrolet ((binary-reader ((a b) left right &body body)
                      `(if (and (eq argument-layout :row)
                                (eq (first ,left) :col) (eq (first ,right) :col))
                           (let ((i (1- (second ,left))) (j (1- (second ,right))))
                             (lambda (row)
                               (multiple-value-bind (,a ,b)
                                   (if (simple-vector-p row)
                                       (values (svref row i) (svref row j))
                                       (values (aref row i) (aref row j)))
                                 ,@body)))
                           (let ((read-left (compile-child ,left)) (read-right (compile-child ,right)))
                             (lambda (arguments)
                               (let ((,a (funcall read-left arguments)) (,b (funcall read-right arguments)))
                                 ,@body))))))
           (case type
             (:bool
              (let ((predicate (integer-comparison-predicate operator)))
                (binary-reader (a b) left right
                               (if (or (eq a +null+) (eq b +null+)) +null+ (funcall predicate a b)))))
             ((:float4 :float8 :numeric)
              (let ((operation (if (eq type :numeric) #'sql-numeric-arithmetic #'sql-float-arithmetic)))
                (binary-reader (a b) left right
                               (if (or (eq a +null+) (eq b +null+)) +null+ (funcall operation operator a b)))))
             (otherwise
              (let ((arithmetic (sql-integer-arithmetic-operator operator)))
                (declare (inline sql-arith))
                ;; A literal width lets SBCL inline only the relevant bounds check.
                (macrolet ((checked-evaluator (width left right arithmetic)
                             `(binary-reader (a b) ,left ,right
                                             (sql-strict-let ((value (sql-arith operator a b ,arithmetic)))
                                               (pg.sql-runtime:check-sql-integer-width value ,width)))))
                  (ecase type
                    (:int2 (checked-evaluator :int2 left right arithmetic))
                    (:int4 (checked-evaluator :int4 left right arithmetic))
                    (:int8 (checked-evaluator :int8 left right arithmetic))))))))))
      (:concat
       (let ((left (compile-child (second expression)))
             (right (compile-child (third expression))))
         (values
          (lambda (arguments)
            (sql-strict-let ((a (funcall left arguments)) (b (funcall right arguments)))
              (sql-text-concat a b)))
          (when concat-length-p
            (lambda (arguments mode)
              (sql-strict-let ((a (funcall left arguments)) (b (funcall right arguments)))
                (native-concat-length a b mode :text))))))))))

(defun bind-row-boolean-operation (operator left right)
  "Compose two row predicates, preserving SQL UNKNOWN and evaluation order.
A missing evaluator on either side declines the entire optimization."
  (when (and left right)
    (ecase operator
      (:and (lambda (row)
              (let ((value (funcall left row)))
                (when value (sql-3val-and value (funcall right row))))))
      (:or (lambda (row)
             (let ((value (funcall left row)))
               (if (eq value t) t (sql-3val-or value (funcall right row)))))))))

(defun integer-row-comparison-p (expression)
  "Recognize integer comparison trees safe to evaluate on a borrowed join row."
  (case (and (consp expression) (first expression))
    ((:and :or) (and (integer-row-comparison-p (second expression))
                     (integer-row-comparison-p (third expression))))
    (:binop (and (eq (expr-type expression) :bool)
                 (simple-scalar-expression-p expression t :native-integer-calls)))))

(defun bind-integer-comparison-value (expression)
  "Keep SQL UNKNOWN distinct from false for consumers such as Boolean aggregates."
  (when (integer-row-comparison-p expression)
    (labels ((bind-term (term)
               (if (eq (first term) :binop)
                   (bind-simple-scalar-expression term :row)
                   (bind-row-boolean-operation (first term)
                                               (bind-term (second term))
                                               (bind-term (third term))))))
      (bind-term expression))))

(defun bind-integer-row-comparison (expression)
  "Reject both false and UNKNOWN at a filter boundary."
  (let ((evaluate (bind-integer-comparison-value expression)))
    (when evaluate (lambda (row) (true-p (funcall evaluate row))))))

(defun signed-integer-filter-operator (operator reversed-p)
  "Return the predicate and, for an ordering comparison, its column-first operator.
All three SQL widths use Lisp integers. EQL also compares bignums by value."
  (let ((predicate (integer-comparison-predicate operator reversed-p)))
    (case predicate
      (= #'eql)
      (/= (lambda (a b) (not (eql a b))))
      ((< > <= >=) (values (symbol-function predicate) predicate)))))
