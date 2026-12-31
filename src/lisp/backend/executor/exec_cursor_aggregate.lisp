;;;; Scalar aggregate readers, borrowed inputs and ungrouped transitions.

(in-package #:pg)

(defun prepare-sum-routine-column-reader (expression)
  "Bind the column of a prepared scalar routine used as an unordered SUM input.
Stored routines still resolve their descriptor for every invocation."
  (when (eq (first expression) :func)
    (let* ((options (cdddr expression))
           (arguments (third expression))
           (argument (first arguments)))
      (unless (or (not (consp argument))
                  (getf options :index-inline-omitted)
                  (getf options :deferred-routine-defaults))
        ;; Widening a signed small integer leaves the Lisp value unchanged.
        (when (and (eq (first argument) :cast)
                   (eq (expr-type argument) :int8)
                   (member (expr-type (second argument)) '(:int2 :int4)))
          (setf argument (second argument)))
        (when (eq (first argument) :col)
          (let ((slot (1- (second argument)))
                (evaluate (getf options :portal-unary-routine-evaluator))
                (signature (getf options :routine-signature)))
            (cond (evaluate
                   (lambda (row) (funcall evaluate (aref row slot))))
                  ((and signature (null (rest arguments))
                        (not (or (getf options :portal-inline-unused-arguments)
                                 (getf options :portal-inline-routine)
                                 (getf options :bootstrap-inline-evaluator)
                                 (getf options :bootstrap-fixed-p))))
                   (let ((collation (getf options :routine-input-collation))
                         (expected-fields (routine-call-record-fields options)))
                     (lambda (row)
                       (let ((value (aref row slot)))
                         (evaluate-stored-scalar-routine
                          (lookup-stored-routine-for-call expression signature)
                          (list value) collation nil expected-fields))))))))))))

(defun native-length-column-input (expression)
  (when (eq (first expression) :func)
    (multiple-value-bind (mode argument) (native-length-input expression)
      (when (and mode (eq (first argument) :col) (integerp (second argument)))
        (values mode argument)))))

(defun prepare-aggregate-length-column-reader (expression)
  "Bind the inline column and length mode before the aggregate consumes its rows."
  (multiple-value-bind (mode argument) (native-length-column-input expression)
    (when mode
      (let ((slot (1- (second argument))))
        (ecase mode
          (:octets (lambda (row) (native-length-inline-value (aref row slot) :octets)))
          (:characters (lambda (row) (native-length-inline-value (aref row slot) :characters))))))))

(defun prepare-aggregate-integer-expression-reader (expression)
  "Bind the checked scalar evaluator for a typed integer expression over a row."
  (when (and (member (first expression) '(:binop :cast :unary :col :const))
             (member (expr-type expression) '(:int2 :int4 :int8))
             (simple-routine-expression-p expression t t))
    (make-simple-routine-expression-evaluator expression :row)))

(defun make-ungrouped-sum-iterator (input expression type &optional scan-polls-p)
  "Pull, evaluate and step one unordered SUM without an intermediate row.
SCAN-POLLS-P means INPUT checks for interrupts during each pull."
  (let ((done nil)
        (evaluate-input (or (prepare-sum-routine-column-reader expression)
                            (prepare-aggregate-length-column-reader expression)
                            (prepare-aggregate-integer-expression-reader expression))))
    (labels ((read-value (input-polls-p)
               (multiple-value-bind (row present origins toast-context presence)
                   (if input-polls-p
                       (sql-iterator-next-after-poll input)
                       (sql-iterator-next input))
                 (when present
                   (with-sql-iterator-row-context (origins toast-context presence)
                     (values (cond (*datum-origin-capture*
                                    (eval-expr-with-origin expression row *query-row-origins*))
                                   ((and evaluate-input (not toast-context) (not *statement-statistics-store*))
                                    (funcall evaluate-input row))
                                   (t (eval-expr expression row)))
                             t))))))
      (make-sql-iterator
       (lambda ()
         (unless done
           ;; Check before the input initializes.
           (multiple-value-bind (value present) (read-value nil)
             (with-query-temp-files ()
                                    (let ((state (make-sum-transition :type type)))
                                      (loop while present
                                            do (setf (sum-transition-value state)
                                                     (sum-aggregate-transition (sum-transition-value state) value type))
                                               (multiple-value-setq (value present) (read-value scan-polls-p)))
                                      (setf done t)
                                      (values (vector (scalar-aggregate-transition-result state))
                                              t (and *datum-origin-capture* (vector nil))))))))
       (lambda () (close-sql-iterator input))))))

(defun ungrouped-sum-descriptor (groups descriptors)
  "Recognize the single SUM that consumes its input before advancing the scan."
  (when (and (null groups) (null (rest descriptors)))
    (let ((descriptor (first descriptors)))
      (when (and (eq (getf descriptor :kind) :sum)
                 (null (getf descriptor :aggregate-sort))
                 (null (getf descriptor :aggregate-filter))
                 (not (eq (getf descriptor :type) :interval)))
        descriptor))))

(defun plain-aggregate-slots (groups descriptors)
  "Bind source positions for group keys and plain transitions.
Return the required prefix width as a second value. COUNT(*) has a
NULL placeholder in the transition row and reads no input column."
  (unless *datum-origin-capture*
    (let ((slots (make-array (+ (length groups) (length descriptors)) :initial-element nil))
          (width 0) (i 0))
      (flet ((include-column (expr)
               (unless (and (eq (first expr) :col) (integerp (second expr)) (plusp (second expr)))
                 (return-from plain-aggregate-slots nil))
               (setf (svref slots i) (1- (second expr))
                     width (max width (second expr)))
               (incf i)))
        (mapc #'include-column groups)
        (dolist (descriptor descriptors (values slots width))
          (unless (plain-scalar-aggregate-p descriptor)
            (return-from plain-aggregate-slots nil))
          (if (and (eq (getf descriptor :kind) :count) (null (getf descriptor :input)))
              (incf i)
              (include-column (getf descriptor :input))))))))

(defun shared-aggregate-column (descriptors &optional (types '(:int2 :int4 :int8)))
  "Identify a single shared input column for plain transitions over TYPES."
  (let ((column nil))
    (dolist (descriptor descriptors column)
      (unless (plain-scalar-aggregate-p descriptor) (return nil))
      (unless (eq (getf descriptor :kind) :count)
        (let ((input (getf descriptor :input)))
          (unless (and (eq (first input) :col)
                       (member (expr-type input) types)
                       (or (not column) (eql (second input) (second column))))
            (return nil))
          (setf column input))))))

(defun bind-ungrouped-scalar-inputs (descriptors scratch)
  "Bind plain scalar arguments in descriptor order as in ExecBuildAggTrans.
Return a second value indicating whether evaluation needs row context."
  (let* ((needs-context nil)
         (readers
           (mapcar (lambda (descriptor)
                     (let ((input (getf descriptor :input)))
                       (when input
                         (or (prepare-aggregate-length-column-reader input)
                             (prepare-aggregate-integer-expression-reader input)
                             (progn
                               (setf needs-context t)
                               (lambda (row) (eval-expr input row)))))))
                   descriptors)))
    (values (lambda (row)
              (loop for reader in readers for slot from 0
                    when reader do (setf (svref scratch slot) (funcall reader row))))
            needs-context)))

(declaim (inline step-scan-aggregate-states))

(defun step-scan-aggregate-states (states kinds input &optional slots (compare #'compare-3way))
  "Use the shared scalar or read each transition's slot from a borrowed row.
COUNT(*) ignores its argument, even when every projected value is NULL."
  (declare (type simple-vector states kinds))
  (dotimes (index (length kinds))
    (let ((value (if slots
                     (let ((slot (svref slots index)))
                       (if slot (svref input slot) +null+))
                     input)))
      (advance-scalar-aggregate states index (svref states index)
                                value (svref kinds index) compare))))

(defun hash-aggregate-build-lengths (node descriptors)
  "Bind native lengths on the build side before retaining or spilling rows.
Like create_hashjoin_plan's small inner target list, keep only the needed
value. Plain aggregate slots cannot represent expressions directly. Reuse
the source position only for non-key columns with one length mode. A bare
COUNT of that column still sees exactly the same NULLs."
  (let* ((join (second node))
         (left-p (getf join :build-left-p))
         (start (if left-p 0 (getf join :left-width)))
         (width (getf join (if left-p :left-width :right-width)))
         (keys (nth (if left-p 0 1) (getf join :hash-keys)))
         (lengths nil))
    (unless (and (eq (first (if left-p (third node) (fourth node))) :seq-scan)
                 (every #'integerp keys)) (return-from hash-aggregate-build-lengths nil))
    (flet ((bind-input (descriptor)
             (let ((input (getf descriptor :input)))
               (if (not (eq (first input) :func))
                   descriptor
                   (multiple-value-bind (mode column) (native-length-column-input input)
                     (unless (and mode
                                  (<= 1 (- (second column) start) width))
                       (return-from hash-aggregate-build-lengths nil))
                     (let* ((slot (- (second column) start 1))
                            (previous (assoc slot lengths)))
                       (when (or (find slot keys) (and previous (not (eq mode (cdr previous)))))
                         (return-from hash-aggregate-build-lengths nil))
                       (unless previous (push (cons slot mode) lengths)))
                     (let ((copy (copy-list descriptor))) (setf (getf copy :input) column) copy))))))
      (let ((bound (mapcar #'bind-input descriptors))
            (output (make-array width)))
        (values bound
                (lambda (row)
                  (replace output row)
                  (loop for (slot . mode) in lengths
                        do (setf (svref output slot) (native-length-inline-value (aref row slot) mode)))
                  (values output t nil)))))))

(defun make-hash-pair-aggregate (child relations descriptors)
  "Like ExecBuildAggTrans, bind plain transition arguments to input slots.
The hash join supplies borrowed rows in logical left-to-right order.
Keep the row-producing path for residuals, row context and EXPLAIN ANALYZE."
  (when (and (eq (first child) :hash-join)
             (null (getf (second child) :hash-residual t))
             (not *query-plan-instrumentation-p*) (not *statement-statistics-store*)
             (not *select-toast-slice-plan*) (not *datum-origin-capture*)
             (integerp (getf (second child) :left-width))
             (integerp (getf (second child) :right-width))
             (every (lambda (descriptor)
                      (or (member (getf descriptor :kind) '(:count :count-expr))
                          (and (member (getf descriptor :kind) '(:min :max :sum :avg))
                               (member (first (getf descriptor :input)) '(:col :func))
                               (member (expr-type (getf descriptor :input)) '(:int2 :int4 :int8)))))
                    descriptors))
    (multiple-value-bind (bound build-length-projector)
        (if (some (lambda (d) (eq (first (getf d :input)) :func)) descriptors)
            (hash-aggregate-build-lengths child descriptors)
            descriptors)
      (unless bound (return-from make-hash-pair-aggregate nil))
      (multiple-value-bind (slots required) (plain-aggregate-slots nil bound)
        (when (and slots (<= required (+ (getf (second child) :left-width) (getf (second child) :right-width))))
          (let* ((join (second child))
                 (width (getf join :left-width))
                 (kinds (map 'simple-vector (lambda (d) (getf d :kind)) descriptors))
                 (states nil) (done nil))
            (flet ((consume (left right)
                     (dotimes (i (length slots))
                       (let* ((slot (svref slots i))
                              (value (cond ((null slot) +null+)
                                           ((< slot width) (aref left slot))
                                           (t (aref right (- slot width))))))
                         (advance-scalar-aggregate states i (svref states i) value (svref kinds i))))))
              (let ((input (make-physical-hash-join-iterator child relations :consume-pair #'consume :build-length-projector build-length-projector)))
                (make-sql-iterator
                 (lambda ()
                   (unless done
                     (setf done t)
                     (with-query-temp-files ()
                                            (setf states (make-aggregate-transition-states descriptors))
                                            (unwind-protect
                                                 (progn (sql-iterator-next input)
                                                        (values (aggregate-transition-results states descriptors) t))
                                              (close-aggregate-transition-states states)))))
                 (lambda () (close-sql-iterator input)))))))))))

(defun make-ungrouped-scalar-iterator (input descriptors &optional scan-polls-p initial-states direct-slots)
  "Consume the current row directly before pulling the next one.
As in ExecBuildAggTrans, bind plain arguments and transitions together.
A shared integer column needs no argument row. Other inputs are evaluated
in descriptor order before stepping any state. After the first pull a
polling heap scan can own the interrupt check. INITIAL-STATES lets a
resident inner scan step the same transitions as the ordinary row path.
DIRECT-SLOTS is a private projection for a terminal scan. The caller
must rule out row context and evaluate every residual before using it."
  (let* ((scratch (make-array (length descriptors) :initial-element +null+))
         (kinds (map 'simple-vector (lambda (descriptor) (getf descriptor :kind)) descriptors))
         (tracks-origins-p (some #'aggregate-transition-retains-origin-p descriptors))
         (column (unless direct-slots (shared-aggregate-column descriptors)))
         (slot (and column (1- (second column))))
         (done nil))
    (multiple-value-bind (read-inputs needs-context)
        (unless (or slot direct-slots) (bind-ungrouped-scalar-inputs descriptors scratch))
      (flet ((consume (states retained)
               (loop for input-polls-p = nil then scan-polls-p
                     do (multiple-value-bind (row present origins toast presence)
                            (if input-polls-p (sql-iterator-next-after-poll input) (sql-iterator-next input))
                          (unless present (return))
                          (let ((general-input-p (or *datum-origin-capture* toast *statement-statistics-store*)))
                            (if (or direct-slots (and slot (not general-input-p)))
                                (step-scan-aggregate-states states kinds (if direct-slots row (aref row slot)) direct-slots)
                                (progn
                                  (cond
                                    (general-input-p
                                     (multiple-value-bind (values input-origins)
                                         (with-sql-iterator-row-context (origins toast presence)
                                           (aggregate-input-row row nil descriptors scratch))
                                       (when (and retained tracks-origins-p)
                                         (step-aggregate-transition-origins states descriptors values input-origins retained 0))))
                                    (needs-context
                                     (with-sql-iterator-row-context (origins toast presence) (funcall read-inputs row)))
                                    (t (funcall read-inputs row)))
                                  (step-scalar-aggregate-states states kinds scratch))))))))
        (declare (inline consume))
        (make-sql-iterator
         (lambda ()
           (unless done
             (with-query-temp-files ()
                                    (let ((states (or initial-states (make-aggregate-transition-states descriptors)))
                                          (retained (when *datum-origin-capture*
                                                      (make-array (length descriptors) :initial-element nil))))
                                      (unwind-protect
                                           (progn
                                             (consume states retained)
                                             (setf done t)
                                             (values (aggregate-transition-results states descriptors) t retained))
                                        (close-aggregate-transition-states states))))))
         (lambda () (close-sql-iterator input)))))))

(defun bind-cross-sum (join input)
  "Summarize one direct integer operand after the inner scan seals.
Bound every product or sum and every intermediate bigint transition
by absolute magnitude. Return NIL as a second value to replay normally
when cancellation could hide overflow. No summary retains a row."
  (when (and (strict-integer-operator input)
             (member (second input) '("+" "-" "*") :test #'equal)
             (eq (first (third input)) :col) (eq (first (fourth input)) :col))
    (multiple-value-bind (slots reverse-p) (join-column-offsets join (third input) (fourth input))
      (when slots
        (let* ((outer (car slots)) (inner (cdr slots))
                                   (op (char (second input) 0))
                                   (limit (ecase (expr-type input) (:int2 32767) (:int4 +int4-max+) (:int8 +int8-max+)))
                                   (ready nil) (n 0) (total 0) (largest 0))
          (lambda (row rows state)
            (unless ready
              (loop for item across rows for x = (aref item inner)
                    do (check-for-interrupts)
                       (unless (eq x +null+)
                         (incf n) (incf total x) (setf largest (max largest (abs x)))))
              (setf ready t))
            (let ((y (aref row outer)))
              (if (or (zerop n) (eq y +null+))
                  (values +null+ t)
                  (let ((bound (if (char= op #\*) (* largest (abs y)) (+ largest (abs y))))
                        (current (sum-transition-value state)))
                    (when (and (<= bound limit)
                               (or (not (eq (sum-transition-type state) :int8))
                                   (<= (+ (if (eq current +null+) 0 (abs current)) (* n bound)) +int8-max+)))
                      (values (ecase op
                                (#\+ (+ total (* n y)))
                                (#\- (if reverse-p (- total (* n y)) (- (* n y) total)))
                                (#\* (* total y)))
                              t)))))))))))

(defun make-cross-aggregate (child relations descriptors)
  "Replace resident Cartesian replays with one transition per outer row.
As in ExecNestLoop, read the first outer tuple before starting the inner.
The first pass, spills and uncertain arithmetic use ordinary row evaluation."
  (when (and (eq (first child) :nested-loop-join) (eq (first (fourth child)) :seq-scan)
             (not *query-plan-instrumentation-p*) (not *statement-statistics-store*)
             (not *select-toast-slice-plan*) (not *datum-origin-capture*))
    (let ((join (second child)))
      (when (and (eq (getf join :type) :inner) (unconditional-join-qual-p (getf join :qual))
                 (not (getf join :qual-prefix-width))
                 (not (physical-join-rescans-inner-p join (fourth child)))
                 (every #'plain-scalar-aggregate-p descriptors))
        (let ((sums (make-array (length descriptors) :initial-element nil))
              (partials (make-array (length descriptors))))
          (loop for d in descriptors for i from 0
                unless (eq (getf d :kind) :count)
                  do (unless (and (eq (getf d :kind) :sum)
                                  (setf (svref sums i) (bind-cross-sum join (getf d :input))))
                       (return-from make-cross-aggregate nil)))
          (let ((states (make-aggregate-transition-states descriptors)))
            (flet ((reduce-inner (row rows)
                     ;; Prove every transition safe before changing any of them.
                     (dotimes (i (length sums))
                       (when (svref sums i)
                         (multiple-value-bind (value safe) (funcall (svref sums i) row rows (svref states i))
                           (unless safe (return-from reduce-inner nil))
                           (setf (svref partials i) value))))
                     (dotimes (i (length sums) t)
                       (if (svref sums i)
                           (advance-scalar-aggregate states i (svref states i) (svref partials i) :sum)
                           (incf (svref states i) (length rows))))))
              (make-ungrouped-scalar-iterator
               (make-replayed-join-iterator child relations nil nil t #'reduce-inner)
               descriptors nil states))))))))
