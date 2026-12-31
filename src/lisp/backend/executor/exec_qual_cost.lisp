;;;; Expression costs and Boolean selectivity for paths, joins and plan estimates.

(in-package #:pg)

(defun stored-scalar-call-cost (node)
  "Return the declared cost of a resolved stored call in cpu_operator_cost units."
  (let* ((options (cdddr node))
         (oid (getf options :routine-oid))
         (routine (when oid (or (getf options :portal-inline-routine)
                                (sql-stored-routine-by-oid oid)))))
    (when routine (pg-routine-effective-cost routine))))

(defun planner-scalar-call-cost (node)
  "Use the resolved overload. C charges one operator for a MinMaxExpr."
  (let ((options (cdddr node))
        (name (second node)))
    (cond ((getf options :routine-oid) (stored-scalar-call-cost node))
          ((member name '("least" "greatest") :test #'equal) 1)
          ((or (getf options :builtin-argument-types) (null (third node)))
           (native-procedure-cost (native-procedure-entry name (getf options :builtin-argument-types)))))))

(defun scalar-conversion-cost-units (source target)
  "Price the conversion before any target typmod is enforced.
Follow find_coercion_pathway, preferring pg_cast to the string fallback.
The local pg_proc subset omits type I/O routines. For the built-in scalar
types below C charges one operator each for output and input."
  (unless (and source target) (return-from scalar-conversion-cost-units nil))
  (when (eq source target) (return-from scalar-conversion-cost-units 0))
  (let ((oid (or (fourth (sql-scalar-cast-function source target))
                 (loop for (nil from to function nil method) in +sql-builtin-casts+
                       when (and (eq from source) (eq to target))
                         return (ecase method (#\b 0) (#\f function) (#\i :io))))))
    (cond ((eql oid 0) 0)
          ((eq oid :io) 2)
          (oid (native-procedure-cost (nth-value 1 (sql-native-procedure-by-oid oid))))
          ((member (cond ((member source '(:text :varchar)) target)
                         ((member target '(:text :varchar)) source))
                   '(:int2 :int4 :int8 :numeric :float4 :float8 :bool :uuid :bytea
                     :date :time :timetz :timestamp :timestamptz :interval :json :jsonb))
           2))))

(defun scalar-cast-cost-units (node)
  "Add one built-in call when varchar or numeric must enforce a typmod.
The same relabel rules that preserve datum origins elide widening checks."
  (let* ((input (second node))
         (source (expr-type input))
         (target (expr-type node))
         (typmod (expr-typmod node))
         (cost (scalar-conversion-cost-units source target)))
    (when (and cost (integerp typmod))
      (cond ((or (= typmod -1)
                 (datum-origin-coercion-compatible-p source (or (expr-typmod input) -1) target typmod))
             cost)
            ((member target '(:varchar :numeric)) (1+ cost))))))

(defun scalar-expression-cost-units (expression &optional join)
  "Count operators and resolved calls in a window argument or join comparison.
With JOIN, also return which inputs supply columns. Stored routine costs in the
whole join qualification are charged separately by EXPLAIN-STORED-SCALAR-COST.
Return NIL for an unknown operand or cost."
  (multiple-value-bind (start end width) (when join (join-input-slot-bounds join))
    (let ((left nil) (right nil) (units 0))
      ;; Two finite pg_proc costs can exceed the single-float range.
      (labels ((charge (cost)
                 (cond ((or (null cost) (and (floatp cost) (sb-ext:float-infinity-p cost))) t)
                       (t (incf units (if (floatp cost) (float cost 1.0d0) cost)) nil)))
               (unpriced-p (node walk)
                 (case (first node)
                   (:col
                    (when join
                      (let ((slot (1- (second node))))
                        (cond ((not (<= 0 slot (1- width))) t)
                              ((<= start slot (1- end)) (setf right t) nil)
                              (t (setf left t) nil)))))
                   ((:binop :unary) (charge 1))
                   (:cast (charge (scalar-cast-cost-units node)))
                   (:func
                    (values (or (unless (and join (getf (cdddr node) :routine-oid))
                                  (charge (planner-scalar-call-cost node)))
                                (some walk (third node))) t))
                   (:coalesce (values (some walk (second node)) t))
                   ((:const :bool :parameter :case-test) (values nil t))
                   ((:and :or :not :is-null :is-bool :case :simple-case) nil)
                   (otherwise t))))
        (unless (some-local-plan-expression #'unpriced-p expression)
          (values units (cond ((and left right) :both) (left :left) (right :right))))))))

(defun join-inequality-cost-units (join term)
  "Count operators in a scalar comparison that references both join inputs.
A restriction on one input needs column statistics instead of scalarltjoinsel.
Reject unknown operands and outer references to avoid guessing their slots."
  (when (and (eq (first term) :binop)
             (member (second term) '("<" "<=" ">" ">=") :test #'equal)
             (not (getf join :qual-prefix-width)))
    (multiple-value-bind (units side) (scalar-expression-cost-units term join)
      (when (eq side :both) units))))

(defun join-equality-filter-estimates (join term match-fraction)
  "Price equality or its negator as a filter on candidate pairs.
Each operand must use just one input. Only direct columns or their
planner-visible aliases can supply statistics. Do not invent a hash key."
  (declare (dynamic-extent match-fraction))
  (let ((a (third term)) (b (fourth term)))
    (when (and (not (getf join :qual-prefix-width))
               (common-hash-join-key-type (expr-type a) (expr-type b)))
      (multiple-value-bind (a-cost a-side) (scalar-expression-cost-units a join)
        (multiple-value-bind (b-cost b-side) (scalar-expression-cost-units b join)
          (when (and (member a-side '(:left :right)) (member b-side '(:left :right))
                     (not (eq a-side b-side)))
            (when (eq a-side :right) (rotatef a b))
            (let* ((left (planner-column-reference a))
                   (right (planner-column-reference b))
                   (pair (cons (when left (1- (second left)))
                               (when right (- (1- (second right)) (join-input-slot-bounds join)))))
                   (fraction (funcall match-fraction (list pair))))
              (when fraction
                (values (if (equal (second term) "<>") (- 1.0d0 fraction) fraction)
                        (+ 1 a-cost b-cost))))))))))

(defun explain-stored-scalar-cost (expressions)
  "Sum declared per-call costs in local scalar expressions, or return NIL for infinity."
  (let ((cost 0.0d0))
    (dolist (expression expressions)
      (some-local-plan-expression
       (lambda (node walk)
         (declare (ignore walk))
         (let ((value (when (eq (first node) :func) (stored-scalar-call-cost node))))
           (when value
             (when (sb-ext:float-infinity-p value)
               (return-from explain-stored-scalar-cost nil))
             (incf cost value)))
         nil)
       expression))
    (* 0.0025d0 cost)))

(defun explain-projection-estimates (targets rows startup total)
  "Charge retained scalar calls per projected row."
  (if (and rows total)
      (let ((cost (explain-stored-scalar-cost (mapcar (lambda (target) (getf target :expr)) targets))))
        (if cost (values rows startup (+ total (* rows cost))) rows))
      (values rows startup total)))

(defun explain-boolean-qual-estimates (qual &optional join match-fraction)
  "Return selectivity and operator count for a fully recognized Boolean tree.
Without JOIN only stored routines qualify. Their calls are charged separately.
JOIN enables inequalities. MATCH-FRACTION also enables = and <> filters and
accepts a list of normalized (left . right) slot pairs, NIL for computed inputs.
Combine OR branches as in clauselist_selectivity_or, charging both branches
as cost_qual_eval does even when execution can short-circuit."
  (case (first qual)
    (:func (when (getf (cdddr qual) :routine-oid) (values (/ 1.0d0 3) 0)))
    (:binop
     (if (and match-fraction (member (second qual) '("=" "<>") :test #'equal))
         (join-equality-filter-estimates join qual match-fraction)
         (let ((units (and join (join-inequality-cost-units join qual))))
           (when units (values (/ 1.0d0 3) units)))))
    (:not
     ;; C can push NOT into a comparison and estimate its negator instead.
     (let ((child (explain-boolean-qual-estimates (second qual))))
       (when child (values (- 1.0d0 child) 0))))
    ((:and :or)
     (multiple-value-bind (left left-units) (explain-boolean-qual-estimates (second qual) join match-fraction)
       (when left
         (multiple-value-bind (right right-units) (explain-boolean-qual-estimates (third qual) join match-fraction)
           (when right
             (values (if (eq (first qual) :and)
                         (* left right)
                         (- (+ left right) (* left right)))
                     (+ left-units right-units)))))))))

(defun planner-filter-selectivity-with-routines (table conjuncts)
  "Combine column statistics with the default estimates for routine predicates."
  (let ((routine-selectivity 1.0d0)
        (column-quals nil))
    (dolist (qual conjuncts)
      (let ((factor (explain-boolean-qual-estimates qual)))
        (if factor
            (setf routine-selectivity (* routine-selectivity factor))
            (push qual column-quals))))
    (let ((column-selectivity (planner-filter-selectivity table (nreverse column-quals))))
      (when column-selectivity (* column-selectivity routine-selectivity)))))

(defun planner-routine-filter-cost-adjustment (conjuncts index-quals)
  "Add residual routine costs and remove the generic charge for routine-only quals."
  (let* ((uncovered (if index-quals
                        (remove-if (lambda (qual) (member qual index-quals :test #'equal)) conjuncts)
                        conjuncts))
         (routine-cost (explain-stored-scalar-cost uncovered)))
    (when routine-cost
      (- routine-cost (planner-filter-cpu-cost 1 (count-if #'explain-boolean-qual-estimates uncovered))))))

(defun planner-filter-cpu-cost (rows qual-count)
  "Charge PostgreSQL's default operator cost per evaluated conjunct."
  (* 0.0025d0 rows qual-count))
