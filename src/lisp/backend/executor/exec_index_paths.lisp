;;;; B-tree equality, parameterized join, expression and range candidates.

(in-package #:pg)

(defun index-paths-for-column (table attnum qual &key value parameter-expr indexes)
  (when (<= 1 attnum (length (pg-class-columns table)))
    (loop for index in (or indexes (table-indexes table))
          when (and (btree-index-p index)
                    (usable-plain-index-p index)
                    (= (length (pg-index-columns index)) 1)
                    (= (first (pg-index-columns index)) attnum))
            append
            (let* ((types (index-types index table))
                   (type (first types))
                   (constant-p (null parameter-expr)))
              (when (if constant-p
                        (indexable-equality-value-p value type)
                        (case type
                          ((:int2 :int4 :int8)
                           (member (expr-type parameter-expr) '(:int2 :int4 :int8)))
                          ((:date :time :timestamp :timestamptz :interval :timetz) (eq (expr-type parameter-expr) type))
                          (:numeric
                           (member (expr-type parameter-expr) '(:int2 :int4 :int8 :numeric)))
                          ((:float4 :float8) (eq type (expr-type parameter-expr)))
                          (otherwise t)))
                (list
                 (make-select-scan-path
                  :kind :index-scan
                  :index index
                  :qual qual
                  :key (when constant-p
                         (encode-index-key (list value) types))
                  :parameter-expr parameter-expr
                  :selectivity
                  (let ((selectivity
                          (if constant-p
                              (planner-equality-selectivity table attnum value)
                              (let ((statistics
                                      (table-statistics-column table attnum)))
                                (if statistics
                                    (/ 1.0d0
                                       (max 1 (pg-column-statistics-distinct-count
                                               statistics)))
                                    0.1d0)))))
                    (if (pg-index-unique-p index)
                        (min selectivity
                             (/ 1.0d0 (max 1 (table-row-estimate table))))
                        selectivity)))))))))

(defun index-paths-for-equality (table qual &optional (column-offset 0) indexes)
  "Find index paths for a column equality with a constant or parameter.
As in PostgreSQL's integer_ops family, integer equality spans widths.
The scan checks the bound value against the index type when it opens."
  (multiple-value-bind (attnum value found-p)
      (equality-column-constant qual)
    (when found-p
      (return-from index-paths-for-equality
        (index-paths-for-column table (- attnum column-offset) qual :indexes indexes :value value))))
  (multiple-value-bind (attnum operator value type parameter) (index-comparison-constant qual)
    (declare (ignore value))
    (when (and (eq (first parameter) :parameter) (string= operator "="))
      (let* ((columns (pg-class-columns table))
             (local (- attnum column-offset))
             (column (and (<= 1 local (length columns)) (aref columns (1- local))))
             (column-type (and column (pg-column-type column))))
        (when (case column-type
                ((:text :varchar) (member type '(:text :varchar)))
                ((:int2 :int4 :int8) (member type '(:int2 :int4 :int8)))
                ((:date :time :timestamp :timestamptz :interval :timetz :numeric :float4 :float8
                        :bytea :jsonb :bit :varbit :uuid :bool) (eq type column-type)))
          (index-paths-for-column table local qual :indexes indexes :parameter-expr parameter))))))

(defun index-paths-for-join-equality (table qual outer-width right-offset)
  "Find parameterized indexes for right-side Vars equated to outer Vars.

Like indxpath.c's parameterized IndexPath discovery, only a simple equality
whose other operand belongs to the already-built outer relation is considered."
  (multiple-value-bind (left right found-p)
      (equality-column-references qual)
    (when found-p
      (loop for (right-var outer-var) in (list (list right left) (list left right))
            for global-attnum = (second right-var)
            for local-attnum = (- global-attnum right-offset)
            when (and (<= 1 local-attnum (length (pg-class-columns table)))
                      (<= 1 (second outer-var) outer-width))
              append (index-paths-for-column
                      table local-attnum qual
                      :parameter-expr outer-var)))))

(defun select-relation-index-for-attnum (attnum relations)
  (position-if
   (lambda (relation)
     (let ((offset (getf relation :offset))
           (width (getf relation :width)))
       (and (< offset attnum) (<= attnum (+ offset width)))))
   relations))

(defun immediate-outer-column (expression)
  "Return a plain column from the immediately enclosing parameter frame."
  (when (and (eq (first expression) :outer-ref) (eql (second expression) 1)
             (eq (first (third expression)) :col))
    (third expression)))

(defun lateral-index-loop-count (range relations)
  "Estimate rescans from the referenced base relation as in indxpath.c get_loop_count.
Only a single outer equality has an unambiguous source and probe count here."
  (let* ((terms (select-index-range-runtime-terms range))
         (column (and (null (rest terms)) (eql 1 (select-index-range-equality-count range))
                      (immediate-outer-column (sixth (first terms)))))
         (position (and column (select-relation-index-for-attnum (second column) relations)))
         (relation (and position (nth position relations)))
         (table (unless (getf relation :virtual-p) (getf relation :table))))
    (if table (max 1 (table-row-estimate table)) 1)))

(defun index-paths-for-reordered-join-equality
    (table qual relation-index relations joined-indices)
  "Find a parameterized path from this relation to any already joined Var."
  (multiple-value-bind (left right found-p)
      (equality-column-references qual)
    (when found-p
      (loop for (right-var outer-var) in (list (list right left) (list left right))
            for local-attnum =
                             (- (second right-var)
                                (getf (nth relation-index relations) :offset))
            for outer-index =
                            (select-relation-index-for-attnum (second outer-var) relations)
            when (and (<= 1 local-attnum (length (pg-class-columns table)))
                      (member outer-index joined-indices))
              append (index-paths-for-column
                      table local-attnum qual
                      :parameter-expr outer-var)))))

(defun index-paths-for-relation-joins
    (table relation-index relations joined-indices joins)
  (loop for join in joins
        append (index-paths-for-reordered-join-equality
                table (getf join :qual) relation-index relations
                joined-indices)))

(defun choose-cheapest-select-path (table candidates &optional outer-rows)
  (reduce (lambda (best path)
            (if (select-path-before-p table path best outer-rows) path best))
          (rest candidates) :initial-value (first candidates)))

(defun choose-join-inner-path (table join outer-rows right-offset)
  (let* ((type (getf join :type))
         (paths (if (member type '(:inner :left))
                    (index-paths-for-join-equality
                     table (getf join :qual) (getf join :left-width)
                     right-offset)
                    nil))
         (seq (make-select-scan-path :kind :seq-scan)))
    (if (null paths)
        seq
        (let* ((best-index
                 (choose-cheapest-select-path table paths outer-rows))
               (index-cost (nested-loop-inner-path-cost
                            table best-index outer-rows))
               (seq-cost (nested-loop-inner-path-cost table seq outer-rows)))
          (if (< index-cost seq-cost) best-index seq)))))

(defun index-path-for-range (table index comparisons &optional allow-unbounded-p predicate-conjuncts)
  (when (or (not (btree-index-p index)) (pg-index-expression-keys index)
            (not (index-predicate-implied-p (pg-index-predicate index) predicate-conjuncts)))
    (return-from index-path-for-range nil))
  (let ((types (index-types index table))
        (equalities nil) (endpoints nil) (selectivity 1.0d0))
    (loop for attnum in (pg-index-columns index)
          for type in types
          for terms = (remove-if-not (lambda (term)
                                       (and (= attnum (first term))
                                            (index-comparison-usable-p term type)))
                                     comparisons)
          for equality = (find "=" terms :test #'string= :key #'second)
          do (if equality
                 (progn
                   (push equality equalities)
                   (setf selectivity (* selectivity
                                        (case (first (sixth equality))
                                          (:outer-ref
                                           (let ((stats (table-statistics-column table attnum)))
                                             (if stats
                                                 (/ (- 1.0d0 (pg-column-statistics-null-fraction stats))
                                                    (max 1 (pg-column-statistics-distinct-count stats)))
                                                 0.1d0)))
                                          ((:parameter :const) 0.1d0)
                                          (otherwise
                                           (planner-equality-selectivity table attnum (third equality)))))))
                 (progn
                   (setf endpoints terms)
                   (when terms
                     (setf selectivity (* selectivity
                                          (or (planner-scalar-bounds-selectivity
                                               table attnum (index-range-cost-terms terms type))
                                              (if (rest terms) 0.1d0 0.333333d0)))))
                   (return))))
    (when (or allow-unbounded-p endpoints (and equalities
                                               (or (rest (pg-index-columns index))
                                                   (eq (first (sixth (first equalities))) :outer-ref)
                                                   (let ((qual (fifth (first equalities))))
                                                     (mixed-datetime-index-pair-p
                                                      (expr-type (third qual)) (expr-type (fourth qual)))))))
      (let* ((equalities (nreverse equalities))
             (terms (append equalities endpoints))
             (quals (mapcar #'fifth terms))
             (range (if (some #'sixth terms)
                        (make-select-index-range :equality-count (length equalities) :runtime-terms terms)
                        (build-select-index-range equalities endpoints types))))
        (when (and (null equalities) endpoints (null (rest endpoints)) (null (pg-index-predicate index)))
          (let ((fraction (planner-range-page-fraction table (first endpoints))))
            (when fraction
              (setf (select-index-range-page-fraction range) fraction
                    selectivity (max selectivity (planner-page-selectivity-floor table fraction))))))
        (make-select-scan-path
         :kind :index-scan :index index :qual (when quals (reduce (lambda (a b) (list :and a b)) quals))
         :range range :selectivity selectivity)))))

(defun index-range-comparisons-needed-p (indexes conjuncts)
  ;; Literal single-column equalities already have their own path.
  ;; An outer reference needs a range template resolved for each cursor.
  (or (some (lambda (index) (rest (pg-index-columns index))) indexes)
      (some (lambda (qual)
              (and (eq (first qual) :binop)
                   (or (member (second qual) '("<" "<=" ">" ">=") :test #'equal)
                       (and (string= (second qual) "=")
                            (or (eq (first (third qual)) :outer-ref)
                                (eq (first (fourth qual)) :outer-ref)
                                (mixed-datetime-comparison-p
                                 (expr-type (third qual)) (expr-type (fourth qual))))))))
            conjuncts)))

(defun expression-index-probe-value (operand type)
  "Match integer_ops across widths without narrowing an unknown parameter.
A literal cast must fit its own target before it can become a probe.
Leave failing casts to execution, where a preceding qual may skip them."
  (let ((input-type (expr-type operand)))
    (cond
      ((eq (first operand) :parameter)
       (when (or (eq type input-type) (index-parameter-width-fits-p input-type type))
         (values nil operand)))
      ((member type '(:int2 :int4 :int8))
       (let* ((cast-p (eq (first operand) :cast))
              (source (if cast-p (second operand) operand)))
         (multiple-value-bind (value constant-p) (simple-equality-constant source)
           (when (and constant-p
                      (index-key-value-fits-p value input-type type)
                      (or (not cast-p)
                          (index-key-value-fits-p value (expr-type source) input-type)))
             value))))
      ((eq type input-type)
       (multiple-value-bind (value constant-p) (simple-equality-constant operand)
         (when (and constant-p (indexable-equality-value-p value type))
           value))))))

(defun expression-index-key-equality (key type conjuncts)
  "Return a constant or typed parameter and its matching equality clause."
  (flet ((match (indexed operand)
           (multiple-value-bind (value parameter) (expression-index-probe-value operand type)
             (when (and (or value parameter)
                        (if (integerp key)
                            (and (eq (first indexed) :col) (eql key (second indexed)))
                            (index-expression-identical-p key indexed)))
               (values value parameter)))))
    (dolist (qual conjuncts)
      (when (and (eq (first qual) :binop) (string= (second qual) "="))
        (multiple-value-bind (value parameter) (match (third qual) (fourth qual))
          (unless (or value parameter)
            (multiple-value-setq (value parameter) (match (fourth qual) (third qual))))
          (when (or value parameter) (return (values value qual parameter))))))))

(defun expression-index-equality-path (table index conjuncts)
  "Match every ordered key after proving the index predicate.
A parameter may supply a probe value, but cannot prove a predicate bound."
  (when (index-predicate-implied-p (pg-index-predicate index) conjuncts)
    (let ((types (index-types index table))
          (unique-p (pg-index-unique-p index))
          (selectivity 0.005d0)
          (terms nil) (runtime-p nil))
      (loop for key in (index-key-specifications index)
            for type in types
            do (multiple-value-bind (value qual parameter)
                   (expression-index-key-equality key type conjuncts)
                 (unless qual (return-from expression-index-equality-path nil))
                 (when parameter (setf runtime-p t))
                 (when (and (not unique-p) (integerp key) (null parameter))
                   (setf selectivity (min selectivity (planner-equality-selectivity table key value))))
                 (push (list nil "=" value type qual parameter) terms)))
      (when terms
        (setf terms (nreverse terms))
        (make-select-scan-path
         :kind :index-scan :index index
         :qual (reduce (lambda (a b) (list :and a b)) (mapcar #'fifth terms))
         :key (unless runtime-p (encode-index-key (mapcar #'third terms) types))
         :range (when runtime-p
                  (make-select-index-range :equality-count (length terms) :runtime-terms terms))
         :selectivity (if unique-p
                          (/ 1.0d0 (max 1 (table-row-estimate table)))
                          selectivity))))))

(defun expression-index-equality-paths (table conjuncts indexes)
  (loop for index in indexes
        for path = (when (and (pg-index-valid-p index) (index-has-expressions-p index))
                     (expression-index-equality-path table index conjuncts))
        when path collect path))
