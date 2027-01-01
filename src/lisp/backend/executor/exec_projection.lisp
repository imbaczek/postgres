;;;; exec_projection.lisp -- Set-returning projection, row projection, and sort projection.

(in-package #:pg)

(declaim (ftype (function (t t &optional t t t t t) *) make-stored-routine-set-iterator))

(defun materialize-routine-set (produce &key record-fields record-values-only-p wire-text-slots)
  "Finish a FROM routine's body before exposing its first row.
A single result that fits the memory budget can be held without a spool.
PRODUCE normally transfers an independently owned SQL value to its receiver.
With RECORD-FIELDS, every value is a record with that validated descriptor.
Store only the row values. Restore the shared descriptor when reading unless
RECORD-VALUES-ONLY-P requests the owned vectors for a FROM scan.
WIRE-TEXT-SLOTS may borrow validated UTF-8 bytes for a terminal wire encoder.
A producer using RECORD-FIELDS can also pass a borrowed fixed row vector
with a second argument of T. Only in-memory retention requires copying it."
  ;; EXEC_ITERATOR is loaded after this file.
  (declare (notinline sql-iterator-next-after-poll))
  (let ((spool nil) (store nil) (complete nil)
                    (first-row nil) (first-row-p nil)
                    (memory-limit (max 1 (effective-query-work-memory-bytes)))
                    (wrap-record-p (and record-fields (not record-values-only-p)))
                    (output-owner *query-temp-cleanup-owner*)
                    (output-quota *query-temp-quota*))
    (unwind-protect
         (progn
           (flet ((spill (spool)
                    ;; Retain the output file after the routine body owner closes.
                    (unless output-owner
                      (error "Query spill files must be created inside WITH-QUERY-TEMP-FILES"))
                    (call-with-query-temp-owner output-owner
                                                (lambda () (query-row-spool-spill spool)) nil)))
             (declare (dynamic-extent #'spill))
             (funcall produce
                      (lambda (value &optional borrowed-row-p)
                        (let* ((*query-temp-quota* output-quota)
                               (row (if (and record-fields (not borrowed-row-p))
                                        (sql-record-values value)
                                        value)))
                          (cond
                            ((and (null spool) (not first-row-p)
                                  (<= (compact-query-row-charge row wire-text-slots) memory-limit))
                             (setf first-row (if borrowed-row-p (copy-query-datum row) row)
                                   first-row-p t))
                            (t
                             (unless spool
                               (setf spool (make-compact-query-row-spool memory-limit)
                                     (query-row-spool-wire-text-slots spool) wire-text-slots)
                               (when first-row-p
                                 (query-row-spool-append spool first-row #'spill)
                                 (setf first-row nil first-row-p nil)))
                             (query-row-spool-append spool row #'spill nil
                                                     (when borrowed-row-p #'copy-query-datum))))))))
           (unless spool
             (return-from materialize-routine-set
               (make-sql-iterator
                (lambda ()
                  (when first-row-p
                    (setf first-row-p nil)
                    (let ((row (shiftf first-row nil)))
                      (values (if wrap-record-p (make-sql-record :fields record-fields :values row) row)
                              t))))
                (lambda () (setf first-row nil first-row-p nil)))))
           (query-row-spool-seal spool)
           (prog1
               (if (query-row-spool-pathname spool)
                   (progn
                     (sb-sys:without-interrupts
                       (setf store (adopt-sealed-query-row-spool spool)))
                     (let ((reader (make-query-replay-reader store :wire-text-slots wire-text-slots)))
                       (make-sql-iterator
                        (if wrap-record-p
                            (lambda ()
                              (multiple-value-bind (row present-p)
                                  (sql-iterator-next-after-poll reader)
                                (when present-p
                                  (values (make-sql-record :fields record-fields :values row) t))))
                            (lambda () (sql-iterator-next-after-poll reader)))
                        (lambda () (close-query-replay-store store)))))
                   ;; The spool owns each retained value. This reader alone
                   ;; owns the private spool, so it can transfer rows as it pops them.
                   (let ((rows (nreverse (shiftf (query-row-spool-rows spool) nil))))
                     (make-sql-iterator
                      (lambda ()
                        (when rows
                          (let ((row (pop rows)))
                            (values (if wrap-record-p
                                        (make-sql-record :fields record-fields :values row)
                                        row)
                                    t))))
                      (lambda () (setf rows nil)))))
             (setf complete t)))
      (unless complete
        (cond (store (close-query-replay-store store))
              (spool
               (discard-query-row-spool spool)))))))

(defun make-integer-series-iterator (start finish &optional (step 1))
  "Stream the inclusive integer range with PostgreSQL's NULL and step behavior."
  (let ((present-p (not (member +null+ (list start finish step)))))
    (when (and present-p (zerop step))
      (ereport "22023" "step size cannot equal zero"))
    (lambda ()
      (if (and present-p (if (plusp step) (<= start finish) (>= start finish)))
          (let ((value start))
            ;; A successor beyond the input width is also beyond FINISH.
            (incf start step)
            (values value t))
          (values nil nil)))))

(defun make-numeric-series-iterator (start finish &optional (step 1))
  "Stream exact numeric values, retaining the start scale and then the addition scale."
  (when (member +null+ (list start finish step))
    (return-from make-numeric-series-iterator (lambda () (values nil nil))))
  (loop for value in (list start finish step)
        for label in '("start value" "stop value" "step size")
        when (sql-numeric-special-p value)
          do (ereport "22023" "~a cannot be ~a" label
                      (if (eq value :numeric-nan) "NaN" "infinity")))
  (let* ((current (sql-numeric-rational start))
         (stop (sql-numeric-rational finish))
         (increment (sql-numeric-rational step))
         (scale (max (sql-numeric-scale start) (sql-numeric-scale step)))
         (factor (expt 10 scale))
         (first-p t))
    (when (zerop increment)
      (ereport "22023" "step size cannot equal zero"))
    (lambda ()
      (if (if (plusp increment) (<= current stop) (>= current stop))
          (let ((value (if first-p start (sql-numeric-result (* current factor) scale))))
            (incf current increment)
            (setf first-p nil)
            (values value t))
          (values nil nil)))))

(defun make-array-subscripts-iterator (array dimension &optional reverse-p)
  "Enumerate one dimension by its SQL bounds, including zero-based catalog vectors."
  (if (or (eq array +null+) (eq dimension +null+) (eq reverse-p +null+))
      (make-integer-series-iterator +null+ +null+)
      (let ((lower (sql-array-lower array dimension))
            (upper (sql-array-upper array dimension)))
        (if reverse-p
            (make-integer-series-iterator upper lower -1)
            (make-integer-series-iterator lower upper)))))

(defun make-array-unnest-iterator (array)
  "Yield array elements in storage order, including SQL NULL elements."
  (let* ((elements (if (eq array +null+) #() (sql-array-elements array)))
         (index 0))
    (lambda ()
      (if (< index (length elements))
          (values (aref elements (prog1 index (incf index))) t)
          (values nil nil)))))

(defun make-sql-set-function-iterator (call environment &optional record-values-only-p wire-text-slots)
  "Make a set iterator and report whether it yields fixed row vectors instead of SQL records."
  (let* ((arguments (mapcar (lambda (argument) (eval-expr argument environment)) (third call)))
         (properties (cdddr call))
         (signature (getf properties :routine-signature))
         (fixed-p (getf properties :bootstrap-fixed-p))
         (builtin
           (when (eq (first call) :set-func)
             (cond (fixed-p (sql-native-procedure-by-oid (getf properties :bootstrap-routine-oid)))
                   ((null signature)
                    (executable-native-builtin (second call) arguments (first (third call)) call)))))
         (iterator (when builtin (scalar-builtin-iterator builtin))))
    (cond ((eq (first call) :single-record)
           (let ((value (eval-func (second call) arguments (first (third call)) call)) (pending t))
             (lambda ()
               (if pending (progn (setf pending nil) (values value t))
                   (values nil nil)))))
          (iterator
           (let ((input (apply iterator arguments)))
             ;; A bootstrap replacement can enter a stored FROM plan, whose
             ;; owner closes SQL iterators rather than bare pull functions.
             (if (and fixed-p (functionp input))
                 (make-sql-iterator input)
                 input)))
          ((and signature (not fixed-p))
           (make-stored-routine-set-iterator
            (lookup-stored-routine-for-call call signature) arguments
            (getf properties :materialize-routine-set-p)
            (getf properties :routine-input-collation)
            (routine-call-record-fields properties) record-values-only-p wire-text-slots))
          (t (ereport "0A000" "unsupported set-returning function ~a" (second call))))))

(defun project-set-row-origins (origins input-width output-width)
  "Repeat input origins and clear generated or NULL-padded set-result slots."
  (when *datum-origin-capture*
    (let ((result (make-array (+ input-width output-width) :initial-element nil)))
      (when origins (replace result origins :end1 (min input-width (length origins))))
      result)))

(declaim (inline project-set-output-slot))

(defun project-set-output-slot (expression width count)
  "Return the zero-based slot of a bare set result after WIDTH source columns."
  (when (eq (first expression) :col)
    (let ((column (second expression)))
      (and (integerp column) (< width column) (<= column (+ width count))
           (- column width 1)))))

(defun fill-project-set-attempt (targets width environment set-values step-set values origins &optional deferred)
  "Fill one expansion attempt in target order, including the final empty attempt.
A sorted input supplies cached values and origins. Only deferred scalars need
evaluation again. STEP-SET advances each referenced slot at most once."
  (declare (type list targets) (type (integer 0 *) width)
           (type simple-vector set-values values)
           (type (or null simple-vector) origins deferred)
           (type function step-set))
  (loop for target in targets for index from 0
        for expression = (getf target :expr)
        for slot = (project-set-output-slot expression width (length set-values))
        do (cond
             (slot
              (funcall step-set slot)
              (setf (aref values index) (aref set-values slot)))
             ((or (null deferred) (aref deferred index))
              (if origins
                  (multiple-value-bind (value origin)
                      (eval-expr-with-origin expression environment *query-row-origins*)
                    (setf (aref values index) value (aref origins index) origin))
                  (setf (aref values index) (eval-expr expression environment)))))))

(defun project-set-next-values (environment sets values visited attempt-function)
  "Advance each set at most once, padding exhausted calls and suppressing an all-empty row.
ATTEMPT-FUNCTION lets fused projection advance sets in target-list order.
VALUES and VISITED are scratch for one expansion attempt. Copy the returned
slots before reusing them."
  (declare (notinline sql-iterator-p))
  (let ((width (length sets))
        (any-row-p nil))
    (fill values +null+)
    (when visited (fill visited 0))
    (flet ((step-set (index)
             (check-for-interrupts)
             (let ((state (aref sets index)))
               ;; Each slot holds its call form, its iterator, or T when exhausted.
               (when (and (not (eq state t))
                          (or (null visited) (zerop (aref visited index))))
                 (when visited (setf (aref visited index) 1))
                 (unless (or (functionp state) (sql-iterator-p state))
                   (setf state (make-sql-set-function-iterator state environment)
                         (aref sets index) state))
                 (multiple-value-bind (value present-p)
                     (if (sql-iterator-p state) (sql-iterator-next state) (funcall state))
                   (if present-p
                       (setf any-row-p t (aref values index) value)
                       (progn
                         (when (sql-iterator-p state) (close-sql-iterator state))
                         (setf (aref sets index) t))))))))
      (declare (dynamic-extent #'step-set))
      (when attempt-function (funcall attempt-function environment values #'step-set))
      (dotimes (index width) (step-set index)))
    (when any-row-p values)))

(defun project-append-row (coercions environment input-origins &optional arm-index)
  "Apply an append arm's coercions, optionally tagging its owned row for a set operation."
  (let* ((width (length coercions))
         (size (if arm-index (1+ width) width))
         (values (make-array size))
         (origins (and *datum-origin-capture* (make-array size :initial-element nil))))
    (loop for expression in coercions for i from 0
          do (multiple-value-bind (value origin)
                 (if *datum-origin-capture*
                     (eval-expr-with-origin expression environment input-origins)
                     (values (eval-expr expression environment) nil))
               (setf (aref values i) value)
               (when origins (setf (aref origins i) origin))))
    (when arm-index (setf (aref values width) arm-index))
    (values (cons values values) origins)))

(defun simple-datum-origin-plan-p (node &optional relations iterator-p worktable seen)
  "Recognize plans whose execution retains detached row origins."
  (case (first node)
    ((:result :seq-scan :index-scan :index-only-scan :bitmap-heap-scan) t)
    ((:filter :project :project-set :limit :window-input :set-op)
     (simple-datum-origin-plan-p (third node) relations iterator-p worktable seen))
    ((:sort :top-n)
     (simple-datum-origin-plan-p
      (if (eq (first node) :top-n) (fourth node) (third node))
      relations iterator-p worktable seen))
    (:window
     (simple-datum-origin-plan-p (third node) relations iterator-p worktable seen))
    ((:hash-distinct :sorted-distinct :distinct-on :hash-distinct-on) (simple-datum-origin-plan-p (third node) relations iterator-p worktable seen))
    (:append
     (every (lambda (arm)
              (simple-datum-origin-plan-p (second arm) relations iterator-p worktable seen))
            (second node)))
    ((:sorted-aggregate :hash-aggregate)
     (simple-datum-origin-plan-p (fourth node) relations iterator-p worktable seen))
    (:subquery-scan (simple-datum-origin-plan-p (fourth node) relations iterator-p worktable seen))
    ((:nested-loop-join :hash-join :merge-join)
     (and (simple-datum-origin-plan-p (third node) relations iterator-p worktable seen)
          (simple-datum-origin-plan-p (fourth node) relations iterator-p worktable seen)))
    (:with-ctes
        (simple-datum-origin-plan-p (third node) relations iterator-p worktable seen))
    (:cte-scan
     (and relations
          (let* ((relation (physical-scan-relation node relations))
                 (definition (getf relation :cte))
                 (plan (or (getf relation :cte-reference-plan)
                           (and definition (sql-cte-plan definition)))))
            (and definition plan (not (member definition seen :test #'eq))
                 (simple-datum-origin-plan-p (query-plan-physical plan)
                                             (subquery-registered-relations plan) t worktable
                                             (cons definition seen))))))
    (:recursive-union
     (and iterator-p
          (simple-datum-origin-plan-p (third node) relations t (second node) seen)
          (simple-datum-origin-plan-p (fourth node) relations t (second node) seen)))
    (:worktable-scan
     (and iterator-p worktable relations
          (eq (getf (physical-scan-relation node relations) :cte) worktable)))
    (otherwise nil)))

(defvar *query-sort-project* nil)

(defvar *query-project-set* nil)

(defun project-set-projection-targets-p (targets width count &optional order)
  "Return true if every target that uses a set result is a bare output slot.
ORDER may contain extra projection expressions. A sort-output reference
uses a visible target which is already checked."
  (flet ((bare-p (expression)
           (or (not (project-set-expression-dependent-p expression width count targets))
               (project-set-output-slot expression width count))))
    (and (every (lambda (target) (bare-p (getf target :expr))) targets)
         (every (lambda (item)
                  (or (eq (caar item) :sort-output) (bare-p (car item))))
                order))))

(defun project-set-projection-node (project &optional order)
  "Return the ProjectSet child of a projection that can run during expansion."
  (when (and (eq (first project) :project) (null (fourth project)))
    (let ((child (third project)))
      (when (and (eq (first child) :project-set)
                 (integerp (fourth child))
                 (not (minusp (fourth child)))
                 (project-set-projection-targets-p
                  (second project) (fourth child) (length (second child)) order))
        child))))

(defun sort-projection-volatile-p (expression)
  "Find calls whose declared volatility requires projection after sorting."
  (some-local-plan-expression
   (lambda (form walk)
     (declare (ignore walk))
     (and (eq (first form) :func)
          (or (getf (cdddr form) :routine-oid)
              (eq (scalar-builtin-family-volatility (second form)) :volatile))))
   expression))

(defun defer-volatile-sort-target-p (target)
  "Keep a selected window key in the sort input even when its window is unused."
  (and (not (getf target :window-sort-key))
       (sort-projection-volatile-p (getf target :expr))))

(defun project-set-expression-dependent-p (expression width count targets)
  ;; Generated slots follow WIDTH source slots. An invalid projected sort-output
  ;; reference conservatively requires expansion.
  (some-local-plan-expression
   (lambda (form walk)
     (case (first form)
       (:col (not (null (project-set-output-slot form width count))))
       (:sort-output
        (let ((slot (second form)))
          (if (and (integerp slot) (<= 1 slot (length targets)))
              (funcall walk (getf (nth (1- slot) targets) :expr))
              t)))))
   expression))

(defun postponable-sort-project-set (node child &optional distinct-node)
  "Return the ProjectSet, input width and calls when sort keys can run first."
  (when (and (not (and distinct-node (eql (fourth distinct-node) 0)))
             (member (first node) '(:sort :top-n))
             (eq (first child) :project) (eq (first (third child)) :project-set))
    (let* ((set-node (third child))
           (width (fourth set-node))
           (calls (second set-node))
           (targets (second child))
           (call-count (length calls)))
      (when (and (integerp width) (not (minusp width)) calls
                 (notany (lambda (entry)
                           (project-set-expression-dependent-p
                            (car entry) width call-count targets))
                         (second node)))
        (values set-node width calls)))))

(defun sort-projection-deferred-slots (node child)
  "Choose volatile targets to evaluate after sorting in either executor.

Sort keys must be computed before sorting.  Keep targets that depend on
ProjectSet output there too.  Deferred targets run only for rows delivered by
the sort or top-N, with their source datum origins."
  (when (and (member (first node) '(:sort :top-n))
             (eq (first child) :project))
    (let* ((targets (second child))
           (set-node (and (eq (first (third child)) :project-set) (third child)))
           (width (and set-node (fourth set-node)))
           (count (and set-node (length (second set-node))))
           (slots (map 'vector
                       (lambda (target)
                         (and (defer-volatile-sort-target-p target)
                              (or (null set-node)
                                  (and (integerp width)
                                       (not (project-set-expression-dependent-p
                                             (getf target :expr) width count targets))))))
                       targets)))
      (dolist (entry (second node))
        (let ((expression (car entry)))
          (when (eq (first expression) :sort-output)
            (let ((slot (second expression)))
              (unless (and (integerp slot) (<= 1 slot (length slots)))
                (return-from sort-projection-deferred-slots nil))
              (setf (aref slots (1- slot)) nil)))))
      (when (find t slots) slots))))

(defun make-sort-project-input-row (environment targets deferred)
  "Compute sort input and retain source origins for deferred targets.

The row remains (projected values . source environment).  Its private origin
sidecar contains target origins followed by source origins; ordinary sort and
spill ownership therefore cover both sets without retaining page pointers."
  (let* ((count (length targets))
         (values (make-array count :initial-element +null+))
         (source-origins *query-row-origins*)
         (origins (and *datum-origin-capture*
                       (make-array (+ count (length environment)) :initial-element nil))))
    (when (and origins source-origins)
      (replace origins source-origins :start1 count
                                      :end2 (min (length environment) (length source-origins))))
    (loop for target in targets for i from 0
          unless (aref deferred i)
            do (multiple-value-bind (value origin)
                   (if *datum-origin-capture*
                       (eval-expr-with-origin (getf target :expr) environment source-origins)
                       (values (eval-expr (getf target :expr) environment) nil))
                 (setf (aref values i) value)
                 (when origins (setf (aref origins i) origin))))
    (values (cons values environment) origins)))

(defun finish-sort-project-row (row targets deferred)
  "Evaluate deferred targets once and return the final projected origins.

The incoming private sidecar contains target origins followed by origins for
ROW's source environment.  Only final target origins leave this projection."
  (let* ((count (length targets))
         (values (copy-seq (car row)))
         (environment (cdr row))
         (packed-origins (and *datum-origin-capture* *query-row-origins*))
         (origins (and packed-origins (subseq packed-origins 0 count)))
         (source-origins (and packed-origins (subseq packed-origins count))))
    (loop for target in targets for i from 0
          when (aref deferred i)
            do (multiple-value-bind (value origin)
                   (if *datum-origin-capture*
                       (eval-expr-with-origin (getf target :expr) environment source-origins)
                       (values (eval-expr (getf target :expr) environment) nil))
                 (setf (aref values i) value)
                 (when origins (setf (aref origins i) origin))))
    (values (cons values environment) origins)))

(defun make-physical-subquery-scan-frame (node relations outer-environment)
  "Capture this scan's outer frame and the source identity of its output rows."
  (let* ((relation (physical-scan-relation node relations))
         (lateral-p (getf relation :lateral-dependent))
         (presence (vector (ensure-select-source-identity relation))))
    (values (make-subquery-parameter-frame
             (if lateral-p outer-environment #()) :capture-p lateral-p)
            presence)))

(defun arithmetic-projection-expression-p (expression)
  "Accept numeric trees the row evaluator can bind without routine context.
Routine validation permits text operations but excludes decimal and float
arithmetic. Share the interpreter's operator checks for these projections."
  (and (member (expr-type expression) '(:int2 :int4 :int8 :numeric :float4 :float8))
       (case (first expression)
         ((:col :const :parameter) t)
         (:cast (arithmetic-projection-expression-p (second expression)))
         (:unary (and (member (second expression) '("+" "-") :test #'string=)
                      (arithmetic-projection-expression-p (third expression))))
         (:binop (and (scalar-arithmetic-type expression)
                      (arithmetic-projection-expression-p (third expression))
                      (arithmetic-projection-expression-p (fourth expression)))))))

(defun bind-temporal-projection (expr)
  "Bind analyzed date, time and interval arithmetic to the existing
operators. Both operands must run before the NULL test. Resolve the
session zone at evaluation time, including on a resumed portal."
  (let ((type (expr-type expr)) (operator (second expr)))
    (when (and (eq (first expr) :binop)
               (member type '(:date :time :timetz :timestamp :timestamptz :interval))
               (member operator '("+" "-" "*" "/") :test #'string=))
      (let* ((left (third expr))
             (right (fourth expr))
             (a-type (expr-type left))
             (b-type (expr-type right))
             (a (bind-scalar-target left))
             (b (bind-scalar-target right)))
        (when (and a b)
          (lambda (row)
            (sql-strict-let ((x (funcall a row)) (y (funcall b row)))
              (if (eq type :date)
                  (sql-date-arithmetic operator x y a-type b-type)
                  (sql-temporal-arithmetic operator x y a-type b-type #'sql-session-timezone)))))))))

(defun bind-scalar-target (expr)
  "Prebind simple projections without evaluating unused CASE arms.
A general expression anywhere in the target list keeps normal evaluation."
  (case (first expr)
    ((:const :col :parameter) (bind-simple-scalar-expression expr :row))
    (:func (bind-jsonb-constructor expr))
    (:concat
     (when (and (eq (expr-type expr) :text)
                (every (lambda (item)
                         (and (eq :text (expr-type item))
                              (or (member (first item) '(:col :const :parameter))
                                  (and (eq (first item) :cast)
                                       (member (expr-type (second item)) '(:int2 :int4 :int8))
                                       (arithmetic-projection-expression-p (second item))))))
                       (list (second expr) (third expr))))
       (bind-simple-scalar-expression expr :row)))
    (:case
        (let ((otherwise (and (third expr) (bind-scalar-target (third expr))))
              (clauses nil))
          (when otherwise
            (loop for (test value) in (second expr)
                  for evaluate = (and (simple-scalar-expression-p test t :row) (bind-scalar-target value))
                  unless evaluate do (return-from bind-scalar-target nil)
                    do (push (cons (bind-simple-scalar-expression test :row) evaluate) clauses))
            (setf clauses (nreverse clauses))
            (lambda (row)
              (loop for (test . evaluate) in clauses
                    when (eq t (funcall test row)) return (funcall evaluate row)
                      finally (return (funcall otherwise row)))))))
    (t
     (if (arithmetic-projection-expression-p expr)
         (bind-simple-scalar-expression expr :row)
         (bind-temporal-projection expr)))))

(defun bind-scalar-projection (targets)
  "Bind operators and typed casts once for a scalar target list.
Keep the source row for ORDER BY and allocate a fresh projection per pull."
  (when (some (lambda (target) (member (first (getf target :expr)) '(:binop :case :func))) targets)
    (let ((readers (loop for target in targets
                         for expr = (getf target :expr)
                         for reader = (bind-scalar-target expr)
                         unless reader do (return-from bind-scalar-projection nil)
                           collect reader))
          (width (length targets)))
      (lambda (row)
        (let ((result (make-array width)))
          (loop for read in readers for slot from 0 do (setf (svref result slot) (funcall read row)))
          (cons result row))))))

(defun project-physical-row (environment targets deferred set-node)
  "Return the projected row and its origins for either execution driver."
  (cond
    (set-node (values environment *query-row-origins*))
    (deferred (make-sort-project-input-row environment targets deferred))
    (*datum-origin-capture*
     (let ((values (make-array (length targets)))
           (origins (make-array (length targets) :initial-element nil)))
       (loop for target in targets for i from 0
             do (multiple-value-bind (value origin)
                    (eval-expr-with-origin (getf target :expr) environment *query-row-origins*)
                  (setf (aref values i) value (aref origins i) origin)))
       (values (cons values environment) origins)))
    (t (values (make-select-result-row environment nil targets) nil))))

(defun physical-buffered-node-child (node)
  "Read the child after a sort bound or aggregate specification, when present."
  (if (member (first node) '(:top-n :hash-aggregate :sorted-aggregate))
      (fourth node)
      (third node)))

(defvar *select-terminal-sort-node* nil
  "The root node of a wire SELECT that only consumes projected values.
Only this node can discard source rows and their metadata during sorting.")

(defun physical-join-rescans-inner-p (join right)
  "Recognize LATERAL and parameterized IndexScan inputs from the physical plan."
  (or (getf join :lateral-dependent)
      (and (eq (first right) :index-scan)
           (physical-index-scan-parameter right))))
