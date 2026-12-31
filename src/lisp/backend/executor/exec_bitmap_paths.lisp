;;;; Lossy index clauses and bitmap candidate construction.

(in-package #:pg)

(defun jsonb-column-literal (qual)
  "Share the same literal proof for GIN and heap rechecks. Never run
SQL at plan time or capture a parameter from an earlier Bind."
  (when (and (eq (first qual) :binop)
             (member (second qual) '("@>" "?" "?|" "?&") :test #'equal)
             (eq (first (third qual)) :col)
             (eq (expr-type (third qual)) :jsonb))
    (let ((right (fourth qual)))
      (case (first right)
        (:const (unless (eq (second right) +null+) (second right)))
        (:array
         (when (and (eq (expr-type right) :text-array)
                    (every (lambda (item) (eq (first item) :const)) (second right)))
           (map 'vector #'second (second right))))))))

(defvar *trigram-planning-context* nil
  "Outermost prepared SELECT, replaced lazily by :STABLE or :MUTABLE.
DML cannot prove the threshold stable while executing RETURNING,
defaults or triggers between input rows.")

(defun trigram-qual-operands (qual)
  "Return the column, search operand and similarity flag. LIKE operators
are directional. Similarity is commutative. Strip a byte-preserving
varchar relabel for matching or remapping a partition key."
  (multiple-value-bind (left right similarity-p)
      (case (first qual)
        (:binop
         (when (member (second qual) '("~~" "~~*") :test #'equal)
           (values (third qual) (fourth qual) nil)))
        (:func
         (when (getf (cdddr qual) :trigram-operator-p)
           (destructuring-bind (left right) (third qual)
             (if (eq (first left) :const)
                 (values right left t)
                 (values left right t))))))
    (let ((column (varchar-text-column-argument left)))
      (when (and (eq (first column) :col) (member (expr-type column) '(:text :varchar)))
        (values column right similarity-p)))))

(defun trigram-literal-pattern (expression)
  "Normalize the parser's ESCAPE call only for two literal text inputs.
Leave invalid escapes to the scalar predicate at execution."
  (case (first expression)
    (:const (and (stringp (second expression)) (second expression)))
    (:func
     (when (and (string= (second expression) "like_escape")
                (equal (getf (cdddr expression) :builtin-argument-types) '(:text :text))
                (every (lambda (item) (and (eq (first item) :const) (stringp (second item))))
                       (third expression)))
       (handler-case
           (sql-like-escape (second (first (third expression))) (second (second (third expression))))
         (pg-error () nil))))))

(defun trigram-stable-threshold-p ()
  "Inspect potentially volatile work only once for a set of candidate
paths, even when a partitioned table has many matching indexes."
  (when (consp *trigram-planning-context*)
    (setf *trigram-planning-context*
          (if (cte-query-volatile-p *trigram-planning-context*) :mutable :stable)))
  (eq *trigram-planning-context* :stable))

(defun trigram-constant-query (qual attnum)
  "Never capture a previous Bind's parameter. A volatile target or
predicate can lower the threshold after the scan has skipped postings."
  (multiple-value-bind (column expression similarity-p) (trigram-qual-operands qual)
    (when (eql (second column) attnum)
      (if similarity-p
          (when (and (eq (first expression) :const) (stringp (second expression))
                     (trigram-stable-threshold-p))
            (trigram-gin-query (second expression) t))
          (let ((pattern (trigram-literal-pattern expression)))
            (when pattern (trigram-gin-query pattern nil)))))))

(defun gin-constant-query (qual index)
  "Opening a posting cursor retains up to one page per token."
  (let* ((attnum (first (pg-index-columns index)))
         (query (if (trigram-index-p index)
                    (trigram-constant-query qual attnum)
                    (let ((value (jsonb-column-literal qual)))
                      (and value (eql (second (third qual)) attnum) (jsonb-gin-query (second qual) value))))))
    (when (and query (gin-query-fits-work-memory-p query))
      query)))

(defun gin-query-selectivity (table attnum query)
  "Estimate candidate rows, including nested hits. A conjunction needs
at most its shortest posting. A disjunction may visit every input row."
  (let* ((stats (table-statistics-column table attnum))
         (frequencies (and stats (pg-column-statistics-gin-token-frequencies stats))))
    (flet ((frequency (token)
             (or (cdr (assoc (postgres-hash-octets token) frequencies)) 0.001d0)))
      (let ((tokens (gin-query-tokens query)))
        (if (eq (gin-query-mode query) :and)
            (reduce #'min tokens :key #'frequency)
            ;; Each surviving TID accounts for at least MINIMUM hits.
            (min 1.0d0 (/ (reduce #'+ tokens :key #'frequency)
                          (max 1 (gin-query-minimum query)))))))))

(defun brin-candidate-fraction (table index selectivity)
  "Estimate whole ranges, as in brincostestimate. Use the absolute
heap correlation so descending data is as useful as ascending data.
With no order statistic, cost a complete scan of the heap."
  (let* ((correlation (abs (or (planner-index-key-correlation table index) 0.0d0)))
         (ranges (ceiling (table-page-estimate table) (brin-pages-per-range index)))
         (minimum (max 1 (ceiling (* ranges selectivity)))))
    (if (< correlation 1.0d-10)
        1.0d0
        (min 1.0d0 (/ minimum (* ranges correlation))))))

(defun brin-filter-key (type term)
  "A BRIN comparison must have the same ordering as its SQL operator.
Integer widths share signed order. Do not compare dates, timestamps or
zoned timestamps across types by their internal representations."
  (let ((op (second term))
        (value (third term))
        (subtype (fourth term)))
    (case op
      (:is-null (list :is-null))
      (:is-not-null (list :not-null))
      (otherwise
       (when (and (integerp value)
                  (or (eq type subtype)
                      (and (member type '(:int2 :int4 :int8)) (member subtype '(:int2 :int4 :int8)))))
         (cons (1+ (position op '("<" "<=" "=" ">=" ">") :test #'string=)) value))))))

(defun brin-index-path (table index conjuncts)
  (let* ((attnum (first (pg-index-columns index)))
         (type (pg-column-type (aref (pg-class-columns table) (1- attnum))))
         (keys nil)
         (terms nil))
    (dolist (qual conjuncts)
      (let* ((term (planner-constant-filter-term qual))
             (key (and (eql attnum (first term)) (brin-filter-key type term))))
        (when key
          (push key keys)
          (push term terms))))
    (when keys
      (let ((fraction (or (planner-column-filter-selectivity table attnum terms) 1.0d0)))
        (make-select-scan-path
         :kind :index-scan :index index :key keys
         :qual (reduce (lambda (a b) (list :and a b)) (mapcar #'fifth terms))
         :selectivity (brin-candidate-fraction table index fraction))))))

(defun lossy-index-paths (table indexes conjuncts)
  "Candidate methods never claim ordering or remove a heap qualification."
  (loop for index in indexes
        when (and (not (btree-index-p index)) (pg-index-relfilenode index) (usable-plain-index-p index))
          append (ecase (pg-index-method index)
                   (:brin
                    (let ((path (brin-index-path table index conjuncts)))
                      (when path (list path))))
                   (:gin
                    (loop with attnum = (first (pg-index-columns index))
                          for qual in conjuncts
                          for query = (gin-constant-query qual index)
                          when query
                            collect (make-select-scan-path
                                     :kind :index-scan :index index :qual qual :key query
                                     :selectivity (gin-query-selectivity table attnum query)))))))

(defun bitmap-pair (op left right)
  "An AND can use either necessary restriction. An OR needs both arms.
As in cost_bitmap_{and,or}_node, estimate independent intersections
and disjoint unions. Never use these estimates to discard candidates."
  (cond ((and left right)
         (let ((a (select-scan-path-selectivity left))
               (b (select-scan-path-selectivity right)))
           (make-select-scan-path :kind op :key (list left right)
                                  :selectivity (if (eq op :bitmap-and) (* a b)
                                                   (min 1.0d0 (+ a b))))))
        ((eq op :bitmap-and) (or left right))))

(defun bitmap-simple-input (table indexes qual)
  "Plan one arm with the ordinary equality and range proofs. A partial
or expression index would need implication in that arm's own context."
  ;; A portal can change TimeZone after collection. A later recheck
  ;; cannot recover offsets skipped using the earlier local midnight.
  (when (and (eq (first qual) :binop)
             (eq :stable (btree-comparison-volatility (expr-type (third qual)) (expr-type (fourth qual)))))
    (return-from bitmap-simple-input nil))
  (let* ((terms (list qual))
         (equalities (index-paths-for-equality table qual 0 indexes))
         (comparisons (and (not equalities) (index-range-comparisons-needed-p indexes terms)
                           (index-range-comparisons terms 0)))
         (candidates (or equalities
                         (when comparisons
                           (loop for index in indexes
                                 for path = (index-path-for-range table index comparisons)
                                 when path collect path)))))
    (first (or candidates (lossy-index-paths table indexes terms)))))

(defun bitmap-combinations (table indexes conjuncts)
  "Bound the search to eight inputs and a small Boolean tree. Keep
complete ORs and consider successively more selective AND subsets.
An unindexed conjunct is still checked by the full filter."
  (when (or (rest conjuncts) (eq (caar conjuncts) :or))
    (let ((indexes (remove-if-not
                    (lambda (index)
                      (and (usable-plain-index-p index)
                           (null (rest (pg-index-columns index)))
                           (pg-index-relfilenode index)))
                    indexes))
          (remaining 24))
      (unless (or (rest indexes)
                  (and indexes (some (lambda (qual) (eq (first qual) :or)) conjuncts)))
        (return-from bitmap-combinations nil))
      (labels ((arm (qual)
                 (when (minusp (decf remaining)) (return-from bitmap-combinations nil))
                 (case (first qual)
                   ((:or :and)
                    (bitmap-pair (if (eq (first qual) :or) :bitmap-or :bitmap-and)
                                 (arm (second qual)) (arm (third qual))))
                   (otherwise (bitmap-simple-input table indexes qual)))))
        (let ((inputs nil) (leaves 0) (paths nil))
          (dolist (qual conjuncts)
            (let ((input (arm qual)))
              (when (and input (not (find qual inputs :test #'equal :key #'select-scan-path-qual)))
                (when (> (incf leaves (bitmap-leaf-count input)) 8) (return-from bitmap-combinations nil))
                (push input inputs))))
          (let ((combined nil))
            (dolist (input (sort inputs #'< :key #'select-scan-path-selectivity) paths)
              (setf combined (bitmap-pair :bitmap-and combined input))
              (unless (eq (select-scan-path-kind combined) :index-scan)
                (push (make-select-scan-path :kind :bitmap-heap-scan :key combined
                                             :selectivity (select-scan-path-selectivity combined))
                      paths)))))))))

(defun index-range-bitmap-path (path)
  "Collect a single bounded B-tree range in heap order, as in the
one-input case of choose_bitmap_and. Runtime and partial bounds need
their own admission proofs. A bitmap always issues heap visits, even
if the ordered scan could have returned data from the index."
  (let ((range (select-scan-path-range path)))
    (when (and range (select-scan-path-qual path)
               (not (select-index-range-runtime-terms range))
               (usable-plain-index-p (select-scan-path-index path)))
      (let ((input (copy-select-scan-path path)))
        (setf (select-scan-path-kind input) :index-scan)
        (make-select-scan-path :kind :bitmap-heap-scan :key input
                               :selectivity (select-scan-path-selectivity input))))))
