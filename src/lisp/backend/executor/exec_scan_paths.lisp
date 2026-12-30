;;;; exec_scan_paths.lisp -- Scan path construction, selectivity, and cost estimation.

(in-package #:pg)

(defstruct select-scan-path
  (kind :seq-scan)
  index
  qual
  key
  parameter-expr
  range
  selectivity merge hash-build-bytes)

(defstruct select-index-range lower upper equality-count runtime-terms page-fraction ordered-p backward-p (loop-count 1))

(defun where-conjuncts (where)
  "Return WHERE's top-level AND terms in source order."
  (if (and where (eq (first where) :and))
      (append (where-conjuncts (second where))
              (where-conjuncts (third where)))
      (if where (list where) nil)))

(defun simple-equality-constant (expr)
  (case (first expr)
    (:const
     (values (second expr) t))
    (:cast
     ;; Explicit casts between integer types preserve the value only
     ;; when it fits. Never evaluate an overflowing cast during planning.
     (let ((value (second expr))
           (type (expr-type expr)))
       (when (and (eq (first value) :const)
                  (member type '(:int2 :int4 :int8))
                  (index-key-value-fits-p (second value) (expr-type value) type))
         (values (second value) t))))
    (:unary
     (let ((value (third expr)))
       (when (and (string= (second expr) "-")
                  (eq (first value) :const)
                  (integerp (second value)))
         ;; Costing can inspect a conjunct that execution short-circuits.
         ;; Leave overflow to the evaluator if it reaches this expression.
         (let ((type (expr-type expr)) (result (- (second value))))
           (when (index-key-value-fits-p result type type)
             (values result t))))))))

(defun equality-column-constant (qual)
  "Only use constants already in the column's units. Mixed datetime
bounds need the range planner's conversion, even for equality."
  (when (and (eq (first qual) :binop)
             (string= (second qual) "="))
    (let ((left (third qual))
          (right (fourth qual)))
      (when (mixed-datetime-comparison-p (expr-type left) (expr-type right))
        (return-from equality-column-constant nil))
      (multiple-value-bind (value constant-p)
          (simple-equality-constant right)
        (when (and (eq (first left) :col) constant-p)
          (return-from equality-column-constant
            (values (second left) value t))))
      (multiple-value-bind (value constant-p)
          (simple-equality-constant left)
        (when (and (eq (first right) :col) constant-p)
          (values (second right) value t))))))

(defun indexable-equality-value-p (value type)
  "Check whether VALUE has a supported representation for an equality index probe."
  (and (not (eq value +null+))
       (case type
         ((:int2 :int4 :int8 :date :time :timestamp :timestamptz) (integerp value))
         ((:pg-lsn :xid8 :oid8) (typep value '(unsigned-byte 64)))
         (:numeric (sql-numeric-p value))
         (:interval (sql-interval-p value))
         (:bool (typep value 'boolean))
         (:uuid (sql-uuid-p value))
         (:inet (typep value 'sql-inet))
         ((:inet-array :pg-lsn-array :xid8-array :oid8-array)
          (and (sql-array-p value)
               (eq (sql-array-element-type-id value) (sql-array-element-type type))))
         (:timetz (sql-timetz-p value))
         (:float4 (typep value 'single-float))
         (:float8 (typep value 'double-float))
         ((:varchar :text :bit :varbit) (stringp value))
         (:bytea (typep value '(vector (unsigned-byte 8))))
         (:jsonb (sql-jsonb-p value))
         (t nil))))

(defun table-statistics-column (table attnum)
  (let* ((statistics (pg-class-statistics table))
         (columns (and statistics (pg-table-statistics-columns statistics))))
    (when (and columns (<= 1 attnum (length columns)))
      (aref columns (1- attnum)))))

(defvar *planner-relation-sizes* :inactive
  "Main-fork page counts for costing alternatives within one SELECT plan.")

(defun planner-relation-pages (relfilenode)
  "Read each relation's extent once per plan, as in get_relation_info.
BUF-NBLOCKS includes unpublished dirty pages and can walk the WAL maps.
Only planner estimates may reuse this count. Execution needs a fresh extent."
  (if (eq *planner-relation-sizes* :inactive)
      (buf-nblocks relfilenode)
      (or (cdr (assoc relfilenode *planner-relation-sizes*))
          (let ((pages (buf-nblocks relfilenode)))
            (push (cons relfilenode pages) *planner-relation-sizes*)
            pages))))

(defun table-row-estimate (table)
  "Scale the last known density to the current extent as in tableam.c.
When a previously empty heap grows, use the usual unmeasured page density."
  (multiple-value-bind (rows pages) (pg-class-reltuples table)
    (cond ((and rows pages (plusp pages))
           (values (round (* rows (planner-relation-pages (pg-class-relfilenode table))) pages)))
          ((and rows (plusp rows)) rows)
          (t (* 100 (planner-relation-pages (pg-class-relfilenode table)))))))

(defun table-page-estimate (table)
  (max 1 (planner-relation-pages (pg-class-relfilenode table))))

(defun planner-equality-selectivity (table attnum value)
  "Use ANALYZE's type-consistent MCV frequencies and residual estimate.

PostgreSQL's selfuncs.c equality estimator applies the query operator when it
compares a constant with MCV values. Reuse ANALYZE's equality helper so fresh
BYTEA vectors match the byte-content values stored in the MCV list."
  (let ((statistics (table-statistics-column table attnum)))
    (if (null statistics)
        0.1d0
        (let* ((mcv (pg-column-statistics-most-common-values statistics))
               (common (and (not (eq value +null+))
                            (assoc value mcv
                                   :test #'analyze-statistics-value-equal-p)))
               (common-fraction (reduce #'+ mcv :key #'cdr :initial-value 0.0d0))
               (remaining-values
                 (max 1 (- (pg-column-statistics-distinct-count statistics)
                           (length mcv))))
               (residual (max 0.0d0
                              (- 1.0d0
                                 (pg-column-statistics-null-fraction statistics)
                                 common-fraction))))
          (min 1.0d0
               (max 0.0d0
                    (or (cdr common)
                        (/ residual remaining-values))))))))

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

(defun planner-random-heap-page-estimate (pages matching-rows)
  "Approximate random heap-page visits under uniform row placement.

costsize.c uses index_pages_fetched's cache-aware Mackert-Lohman estimate;
this Poisson approximation stays monotone and bounded for the small planner."
  (if (zerop matching-rows)
      0
      (min pages
           (ceiling (* pages
                       (- 1.0d0
                          (exp (- (/ matching-rows (float pages 1.0d0))))))))))

(defun planner-index-key-correlation (table index)
  "Return the leading index key's heap-order statistic with the suffix discount."
  (let* ((columns (pg-index-columns index))
         (statistics (when columns (table-statistics-column table (first columns))))
         (correlation (when statistics (pg-column-statistics-correlation statistics))))
    (when correlation
      (if (rest columns) (* 0.75d0 correlation) correlation))))

(defun planner-ordered-index-heap-cost (table index pages index-rows selectivity &optional page-fraction)
  "Interpolate random and sequential heap visits using squared key correlation.
Use cost_index's first random visit plus sequential visits for a clustered scan."
  (let* ((random-pages (if page-fraction
                           (min (ceiling index-rows) (ceiling (* pages (max page-fraction selectivity))))
                           (planner-random-heap-page-estimate pages index-rows)))
         (random-cost (* 4.0d0 random-pages))
         (correlation (planner-index-key-correlation table index)))
    (if (and correlation (plusp index-rows))
        (let ((sequential-cost (+ 3.0d0 (max 1 (ceiling (* pages selectivity))))))
          (+ random-cost (* correlation correlation (- sequential-cost random-cost))))
        random-cost)))

(defun index-descent-cpu-cost (rows levels)
  (* 0.0025d0 (+ (* 50 levels) (ceiling (log (max 1 rows) 2d0)))))

(defun repeated-index-scan-cost (rows pages index-pages levels selectivity index-rows loops)
  "Amortize distinct page reads as in cost_index and genericcostestimate.
B-tree descent CPU follows btcostestimate and is paid on every probe."
  (let* ((leaf-visits (max 1 (ceiling (* index-pages selectivity))))
         (index-reads (planner-random-heap-page-estimate index-pages (* loops leaf-visits)))
         (heap-reads (planner-random-heap-page-estimate pages (* loops index-rows)))
         (descent (index-descent-cpu-cost rows levels))
         (startup (+ descent (* 4.0d0 (/ index-reads loops)))))
    (values (+ startup (* 4.0d0 (/ heap-reads loops)) (* 0.015d0 index-rows))
            index-rows startup)))

(defun gin-collection-cost (query candidates levels)
  "Charge the entry tree descent per key and each packed posting page."
  (let* ((searches (length (gin-query-tokens query)))
         (startup (* 4.0d0 levels searches))
         (postings (ceiling candidates +gin-posting-capacity+)))
    (values (+ startup (* 4.0d0 postings) (* 0.005d0 candidates)) startup)))

(defun gin-scan-cost (query pages candidates levels)
  "The TID-ordered stream visits each heap page at most once."
  (let* ((heap-pages (planner-random-heap-page-estimate pages candidates))
         (page-cost (- 4.0d0 (* 3.0d0 (sqrt (/ (float heap-pages 1.0d0) pages))))))
    (multiple-value-bind (cost startup) (gin-collection-cost query candidates levels)
      (values (+ cost (* heap-pages page-cost) (* 0.01d0 candidates))
              candidates startup))))

(defun brin-scan-cost (pages rows index-pages selectivity)
  "Summaries reside in the sequential range map, so pay for the index
once, then for every candidate heap page and all its tuples. The
ordinary filter above the scan charges for the complete recheck."
  (let ((candidates (* rows selectivity))
        (visited (ceiling (* pages selectivity))))
    (values (+ index-pages visited (* candidates 0.01d0)) candidates index-pages)))

(defun bitmap-direct-union-p (input)
  "As in MultiExecBitmapOr, insert an index arm into the existing map."
  (and (eq (select-scan-path-kind input) :bitmap-or)
       (eq (select-scan-path-kind (second (select-scan-path-key input))) :index-scan)))

(defun gin-query-workspace-bytes (query)
  "Bound storage retained by GIN as the number of posting cursors grows.
On 64-bit SBCL the scan and pivot vector header cost 64 bytes. Allow
for an owned page with header, cursor, list cell and aligned pivot slot
per token, even when some postings are absent."
  (+ 64 (* (+ +blcksz+ 16 64 16 16) (length (gin-query-tokens query)))))

(defun bitmap-subtree-workspace (input)
  "Estimate simultaneously live maps, largest GIN scratch and the largest
fraction stored before an AND intersection. A temporary right subtree needs
its own estimate rather than its final result selectivity."
  (if (eq (select-scan-path-kind input) :index-scan)
      (values 1
              (if (eq :gin (pg-index-method (select-scan-path-index input)))
                  (gin-query-workspace-bytes (select-scan-path-key input))
                  0)
              (or (select-scan-path-selectivity input) 1.0d0))
      (destructuring-bind (left right) (select-scan-path-key input)
        (multiple-value-bind (left-maps left-scratch left-fraction)
            (bitmap-subtree-workspace left)
          (multiple-value-bind (right-maps right-scratch right-fraction)
              (bitmap-subtree-workspace right)
            (values (max left-maps
                         (+ right-maps (if (bitmap-direct-union-p input) 0 1)))
                    (max left-scratch right-scratch)
                    (if (eq (select-scan-path-kind input) :bitmap-or)
                        (+ left-fraction right-fraction)
                        (max left-fraction right-fraction))))))))

(defun bitmap-workspace (input budget)
  "Return each map's share, the largest posting workspace and an
estimate of the largest fraction collected in one map. AND may shrink
its result only after both arms have been built. OR can put both sets
of TIDs in the same map. Estimates choose initial allocation and never
limit precision. Only one GIN cursor set runs at a time."
  (multiple-value-bind (maps scratch fraction) (bitmap-subtree-workspace input)
    (if (< scratch budget)
        (values (floor (- budget scratch) maps) scratch fraction)
        (values 0 0))))

(defun bitmap-leaf-count (input)
  "Count probes against the planner's limit, including direct OR arms."
  (if (eq (select-scan-path-kind input) :index-scan)
      1
      (loop for child in (select-scan-path-key input) sum (bitmap-leaf-count child))))

(defun bitmap-input-cost (table input)
  "Return the index work before heap access and the largest input
in heap pages. The latter estimates pressure on each exact offset array."
  (let* ((rows (table-row-estimate table))
         (pages (table-page-estimate table))
         (candidates (* rows (select-scan-path-selectivity input)))
         (visited (planner-random-heap-page-estimate pages candidates)))
    (case (select-scan-path-kind input)
      (:index-scan
       (let* ((index (select-scan-path-index input))
              (size (max 1 (planner-relation-pages (pg-index-relfilenode index))))
              (levels (max 1 (ceiling (log size 100)))))
         (ecase (pg-index-method index)
           (:btree (values (+ (* 4.0d0 levels) (* size (select-scan-path-selectivity input))
                              ;; Charge two more operators per TID for locating
                              ;; the page and merging the offset into its set.
                              (* 0.0125d0 candidates))
                           visited))
           (:gin (values (gin-collection-cost (select-scan-path-key input) candidates levels) visited))
           (:brin (values size 0)))))
      (otherwise
       (loop with cost = 0.25d0 and largest = visited
             for child in (select-scan-path-key input)
             do (multiple-value-bind (subtotal width) (bitmap-input-cost table child)
                  (incf cost subtotal)
                  (setf largest (max largest width)))
             finally (return (values cost largest)))))))

(defun bitmap-heap-cost (table input)
  "Charge all index collection at startup. As in cost_bitmap_heap_scan,
interpolate the heap I/O price and include lossy rechecks. The ordinary
filter adds predicate CPU for each row delivered by this node."
  (let* ((rows (table-row-estimate table))
         (pages (table-page-estimate table))
         (matches (* rows (select-scan-path-selectivity input)))
         (budget (bitmap-workspace input (effective-query-work-memory-bytes))))
    (multiple-value-bind (startup largest) (bitmap-input-cost table input)
      (multiple-value-bind (capacity bytes) (tbm-layout pages budget)
        (let* ((extra (if (zerop bytes) pages (max 0 (- largest capacity))))
               (visited (min pages (+ extra (planner-random-heap-page-estimate pages matches))))
               (candidates (min rows (+ matches (* rows (/ extra pages)))))
               (price (if (< visited 2) 4.0d0 (- 4.0d0 (* 3.0d0 (sqrt (/ (float visited 1.0d0) pages)))))))
          (values (+ startup (* visited price) (* 0.01d0 candidates)) candidates startup))))))

(defun index-path-page-cost (table path pages index-pages rows selectivity)
  "Discount only heap I/O by the estimated all-visible fraction, as
cost_index does. Charge the leaf walk even on a fully visible heap."
  (let* ((index (select-scan-path-index path))
         (range (select-scan-path-range path))
         (fraction (when (and range (= 1 (select-index-range-loop-count range)))
                     (select-index-range-page-fraction range)))
         (heap (planner-ordered-index-heap-cost table index pages rows selectivity fraction)))
    (if (eq (select-scan-path-kind path) :index-only-scan)
        (+ (* heap (- 1.0d0 (planner-visible-fraction table pages)))
           (* selectivity index-pages))
        heap)))

(defun select-scan-path-cost (table path)
  "Return a scan's total cost, row estimate, and startup cost using costsize.c's page/tuple model.

The constants intentionally follow costsize.c's default sequential page,
random page, and tuple CPU costs; this is a stable first choice model rather
than a configurable cost GUC surface."
  (when (eq (select-scan-path-kind path) :bitmap-heap-scan)
    (return-from select-scan-path-cost (bitmap-heap-cost table (select-scan-path-key path))))
  (let* ((rows (table-row-estimate table))
         (pages (table-page-estimate table)))
    (if (eq (select-scan-path-kind path) :seq-scan)
        (values (+ pages (* rows 0.01d0)) rows 0.0d0)
        (let* ((index (select-scan-path-index path))
               (index-pages (max 1 (planner-relation-pages (pg-index-relfilenode index))))
               (levels (max 1 (ceiling (log index-pages 100))))
               (selectivity (or (select-scan-path-selectivity path) 0.1d0))
               (index-rows (* rows selectivity))
               (startup-cost (* 4.0d0 levels))
               (range (select-scan-path-range path))
               (ordered (and range (select-index-range-ordered-p range))))
          (case (pg-index-method index)
            (:gin (return-from select-scan-path-cost
                    (gin-scan-cost (select-scan-path-key path) pages index-rows levels)))
            (:brin (return-from select-scan-path-cost
                     (brin-scan-cost pages rows index-pages selectivity))))
          (if (and range (not ordered) (> (select-index-range-loop-count range) 1)
                   (<= (+ pages index-pages) *smgr-clean-limit-pages*))
              (repeated-index-scan-cost rows pages index-pages levels selectivity index-rows
                                        (select-index-range-loop-count range))
              ;; cost_index interpolates by physical correlation even
              ;; when the caller has no ORDER BY requirement.
              (let ((heap-cost (index-path-page-cost table path pages index-pages index-rows selectivity)))
                (values (+ startup-cost heap-cost (* 0.01d0 index-rows))
                        index-rows startup-cost)))))))

(defun select-scan-path-row-estimate (table path)
  (* (table-row-estimate table)
     (if (member (select-scan-path-kind path) '(:index-scan :index-only-scan :bitmap-heap-scan))
         (or (select-scan-path-selectivity path) 0.1d0)
         1.0d0)))

(defun select-path-spool-spill-page-cost (table path)
  "Estimate sequential I/O pages for a materialized inner that spills.

Like costsize.c:cost_material, this charges a sequential page write at
materialization and a page read per replay. PostgreSQL BLCKSZ (8192 bytes)
approximates tuple spool size from relation pages and path selectivity."
  (let* ((selectivity (if (eq (select-scan-path-kind path) :index-scan)
                          (or (select-scan-path-selectivity path) 0.1d0)
                          1.0d0))
         (spool-bytes (* 8192 (table-page-estimate table) selectivity))
         (memory-limit (max 1 (effective-query-work-memory-bytes))))
    (if (> spool-bytes memory-limit)
        (/ spool-bytes 8192.0d0)
        0.0d0)))

(defun nested-loop-inner-path-cost (table path outer-rows)
  "Estimate an inner path using its parameterization and replay strategy.

Unparameterized SeqScan and IndexScan inputs are cached by
the nested-loop iterator, like nodeMaterial.c, so their access cost is
paid once and later passes pay tuple replay plus possible spill reads. A
parameterized IndexScan is rescanned per outer row, as in nodeIndexscan.c."
  (let* ((scan-cost (select-scan-path-cost table path))
         (loops (max 1.0d0 outer-rows))
         (spill-pages (select-path-spool-spill-page-cost table path)))
    (if (select-scan-path-parameter-expr path)
        (* loops scan-cost)
        (+ scan-cost
           ;; The first inner pass writes spilled tuples; each later pass reads
           ;; the same spool sequentially, matching nodeMaterial.c's rescan cost.
           spill-pages
           (* (max 0.0d0 (1- loops))
              (+ (* (select-scan-path-row-estimate table path) 0.01d0)
                 spill-pages))))))

(defun select-path-before-p (table left right &optional outer-rows)
  (if outer-rows
      (< (nested-loop-inner-path-cost table left outer-rows)
         (nested-loop-inner-path-cost table right outer-rows))
      (< (select-scan-path-cost table left)
         (select-scan-path-cost table right))))

(defun planner-column-reference (expression)
  "Expose a column through pinned identity calls without replacing the call."
  (loop while (and (consp expression) (eq (first expression) :func)
                   (getf (cdddr expression) :portal-inline-identity-p))
        for input = (first (third expression))
        do (unless (and (eq (expr-type expression) (expr-type input))
                        (eql (expr-collation expression) (expr-collation input)))
             (return-from planner-column-reference nil))
           (setf expression input))
  (when (and (consp expression) (eq (first expression) :col)) expression))

(defun equality-column-references (qual)
  "Return the two column references in a planner-visible equality."
  (when (and (consp qual) (eq (first qual) :binop) (equal (second qual) "="))
    (let ((left (planner-column-reference (third qual)))
          (right (planner-column-reference (fourth qual))))
      (when (and left right) (values left right t)))))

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

(defun mixed-datetime-index-pair-p (column-type input-type)
  (case column-type
    (:date (eq input-type :timestamp))
    (:timestamp (eq input-type :date))
    (:timestamptz (member input-type '(:date :timestamp)))))

(defun mixed-datetime-index-bound (column-type input-type operator value)
  "Translate a mixed datetime bound into the column's storage units."
  (when (integerp value)
    (if (eq column-type :date)
        (cond ((= value +int8-min+) (values operator (- #x80000000)))
              ((= value +int8-max+) (values operator #x7fffffff))
              (t (multiple-value-bind (days clock) (floor value +sql-microseconds-per-day+)
                   (cond ((zerop clock) (values operator days))
                         ((string= operator "<") (values "<=" days))
                         ((string= operator ">=") (values ">" days))
                         ((not (string= operator "=")) (values operator days))))))
        (multiple-value-bind (bound overflow)
            (sql-local-datetime-bound value input-type (eq column-type :timestamptz))
          (cond ((not overflow) (values operator bound))
                ((char= (char operator 0) #\<)
                 (values (if (plusp overflow) "<" "<=") bound))
                ((char= (char operator 0) #\>)
                 (values (if (plusp overflow) ">=" ">") bound)))))))

(defun index-comparison-constant (qual &optional local-datetime-range-p)
  "Return a column comparison with a constant or runtime probe, column first."
  (when (eq (first qual) :binop)
    (let* ((operator (second qual))
           (left (third qual))
           (right (fourth qual))
           (reverse (cdr (assoc operator '(("=" . "=") ("<" . ">") ("<=" . ">=")
                                           (">" . "<") (">=" . "<="))
                                :test #'string=))))
      (when reverse
        (when (and (not (eq (first left) :col)) (eq (first right) :col))
          (rotatef left right)
          (setf operator reverse))
        (when (eq (first left) :col)
          (let ((column-type (expr-type left))
                (value-type (expr-type right)))
            (multiple-value-bind (value literal-p) (simple-equality-constant right)
              (cond
                ((mixed-datetime-comparison-p column-type value-type)
                 (when (and local-datetime-range-p
                            (mixed-datetime-index-pair-p column-type value-type))
                   (cond
                     ((and literal-p (eq column-type :timestamptz))
                      ;; Session TimeZone is resolved when a scan opens.
                      (values (second left) operator value value-type right))
                     (literal-p
                      (multiple-value-bind (bound-operator bound-value)
                          (mixed-datetime-index-bound column-type value-type operator value)
                        (when bound-operator
                          (values (second left) bound-operator bound-value column-type))))
                     ((eq (first right) :parameter)
                      (values (second left) operator nil value-type right)))))
                (literal-p (values (second left) operator value value-type))
                ((or (eq (first right) :parameter)
                     (and (eq (first right) :outer-ref) (string= operator "=")))
                 (values (second left) operator nil value-type right))))))))))

(defun index-key-value-fits-p (value value-type index-type)
  (and (indexable-equality-value-p value index-type)
       (case index-type
         (:int2 (and (member value-type '(:int2 :int4 :int8)) (typep value '(signed-byte 16))))
         (:int4 (and (member value-type '(:int2 :int4 :int8)) (typep value '(signed-byte 32))))
         (:int8 (and (member value-type '(:int2 :int4 :int8)) (typep value '(signed-byte 64))))
         (:numeric (member value-type '(:int2 :int4 :int8 :numeric)))
         ((:bool :uuid :inet :inet-array :pg-lsn :xid8 :oid8 :pg-lsn-array :xid8-array :oid8-array :date :time :timestamp :timestamptz :float4 :float8 :bytea :interval :timetz :bit :varbit)
          (eq value-type index-type))
         ((:text :varchar) (member value-type '(:text :varchar)))
         (otherwise nil))))

(defun index-range-comparisons (conjuncts offset)
  (loop for qual in conjuncts
        append (multiple-value-bind (attnum operator value type parameter) (index-comparison-constant qual t)
                 (when attnum (list (list (- attnum offset) operator value type qual parameter))))))

(defun tighter-index-scan-bound (candidate bound direction)
  (if (or (null bound)
          (let ((order (* direction (key-compare (btree-scan-bound-prefix candidate)
                                                 (btree-scan-bound-prefix bound)))))
            (or (plusp order)
                (and (zerop order) (not (btree-scan-bound-inclusive-p candidate))))))
      candidate
      bound))

(defun index-scan-range-endpoints (comparisons prefix types)
  "Find the tightest endpoints for the first key after the equality prefix."
  (let ((lower nil) (upper nil))
    (loop for (nil operator value) in comparisons
          for bound = (make-btree-scan-bound
                       :prefix (encode-index-key (append prefix (list value)) types)
                       :inclusive-p (= (length operator) 2))
          do (if (string= operator ">" :end1 1)
                 (setf lower (tighter-index-scan-bound bound lower 1))
                 (setf upper (tighter-index-scan-bound bound upper -1))))
    (values lower upper)))

(defun index-parameter-width-fits-p (input-type type)
  "Every value of the parameter type must fit the encoded integer key."
  (case type
    (:int2 (eq input-type :int2))
    (:int4 (member input-type '(:int2 :int4)))
    (:int8 (member input-type '(:int2 :int4 :int8)))))

(defun index-comparison-usable-p (comparison type)
  (if (sixth comparison)
      (let ((input-type (fourth comparison)))
        ;; Every value in a narrower integer type fits the wider key.
        ;; Values of wider types can be outside the encoded key range.
        (case type
          ((:int2 :int4 :int8) (index-parameter-width-fits-p input-type type))
          ((:date :time :timestamp :timestamptz :numeric :float4 :float8
                  :bytea :interval :timetz :bool :uuid :inet :inet-array :pg-lsn :xid8 :oid8 :pg-lsn-array :xid8-array :oid8-array :text :varchar :bit :varbit)
           (or (eq input-type type) (mixed-datetime-index-pair-p type input-type)))))
      (index-key-value-fits-p (third comparison) (fourth comparison) type)))

(defun build-select-index-range (equalities endpoints types)
  (let* ((prefix (mapcar #'third equalities))
         (prefix-bound (when prefix
                         (make-btree-scan-bound :prefix (encode-index-key prefix types)))))
    (multiple-value-bind (lower upper) (index-scan-range-endpoints endpoints prefix types)
      (make-select-index-range
       :lower (or lower
                  (when upper
                    ;; A strict upper comparison excludes the physical NULL run.
                    (make-btree-scan-bound :prefix (encode-index-key (append prefix (list +null+)) types)
                                           :inclusive-p nil))
                  prefix-bound)
       :upper (or upper prefix-bound)
       :equality-count (length prefix)))))

(defun planner-scalar-range-type-p (type)
  (member type '(:int2 :int4 :int8 :date :time :timestamp :timestamptz :float4 :float8 :numeric :uuid)))

(defun planner-scalar-range-types-compatible-p (column-type value-type)
  (and (planner-scalar-range-type-p column-type)
       (or (eq column-type value-type)
           (and (member column-type '(:int2 :int4 :int8 :numeric))
                (member value-type '(:int2 :int4 :int8 :numeric))))))

(defun planner-nonfinite-bound-side (value)
  "Locate a non-finite bound relative to every finite scalar."
  (case value
    (:numeric-negative-infinity -1)
    ((:numeric-positive-infinity :numeric-nan) 1)
    (otherwise
     (when (floatp value)
       (cond ((sb-ext:float-nan-p value) 1)
             ((sb-ext:float-infinity-p value) (if (minusp value) -1 1)))))))

(defun planner-range-scalar (value)
  "Map finite sample values to an ordered, catalog-readable number."
  (cond ((integerp value) (when (<= (integer-length value) 1024) value))
        ;; A UUID's B-tree and SQL order is unsigned memcmp over all
        ;; sixteen octets. Preserve differing suffixes even for UUIDs
        ;; with a long common prefix.
        ((sql-uuid-p value)
         (let ((bytes (sql-uuid-bytes value)))
           ;; Accumulate unboxed words before combining them. A bytewise
           ;; reduction allocates a bignum at every step past the fixnum limit.
           (flet ((word (start)
                    (loop with n of-type (unsigned-byte 64) = 0
                          for i from start below (+ start 8)
                          do (setf n (logior (ash n 8) (aref bytes i)))
                          finally (return n))))
             (logior (ash (word 0) 64) (word 8)))))
        ;; Very sparse numerics can encode a large power of ten cheaply.
        ;; Limit projection work even when the stored datum itself is small.
        ((and (sql-decimal-p value)
              (<= (abs (sql-decimal-scale value)) 308)
              (<= (integer-length (sql-decimal-coefficient value)) 1024))
         (sql-numeric-rational value))
        ((and (floatp value)
              (not (or (sb-ext:float-nan-p value) (sb-ext:float-infinity-p value))))
         (rational value))))

(defun planner-histogram-endpoint-adjustment (statistics bounds scalar less-p inclusive-p buckets)
  "Correct the interpolated histogram CDF for the equality mass, as in selfuncs.c.
Flat buckets already carry point masses, so they use the unadjusted CDF."
  (let* ((distinct (- (or (pg-column-statistics-distinct-count statistics) 0)
                      (length (pg-column-statistics-most-common-values statistics))))
         (low (first bounds))
         (first-high (second bounds)))
    (if (and (> distinct 1) (<= low scalar (car (last bounds)))
             (not (loop for (a b) on bounds while b thereis (= a b))))
        (let* ((weight (/ 1.0d0 (max distinct buckets)))
               (first-bin-bonus
                 (if (< scalar first-high)
                     (* weight (float (/ (- first-high scalar) (- first-high low)) 1.0d0))
                     0.0d0))
               (delta (- first-bin-bonus
                         (if (if less-p (not inclusive-p) inclusive-p) weight 0.0d0))))
          (if less-p delta (- delta)))
        0.0d0)))

(defun planner-scalar-range-selectivity (table attnum operator value value-type
                                         &optional (scalar (planner-range-scalar value)))
  "Combine exact sample MCV mass with the remaining histogram distribution."
  (let* ((statistics (table-statistics-column table attnum))
         (column-type (pg-column-type (aref (pg-class-columns table) (1- attnum))))
         (bounds (and statistics (pg-column-statistics-histogram-bounds statistics)))
         (side (unless scalar (planner-nonfinite-bound-side value))))
    (when (and statistics (or scalar side)
               (planner-scalar-range-types-compatible-p column-type value-type))
      (let* ((less-p (char= (char operator 0) #\<))
             (inclusive-p (= (length operator) 2))
             (mcv-mass 0.0d0)
             (matching-mcv 0.0d0)
             (buckets (1- (length bounds)))
             (full-buckets 0)
             (partial 0.0d0))
        (declare (type fixnum full-buckets) (type double-float partial))
        (dolist (entry (pg-column-statistics-most-common-values statistics))
          (incf mcv-mass (cdr entry))
          (let* ((key (if (eq column-type :uuid) (planner-range-scalar (car entry)) (car entry)))
                 (order (case column-type
                          (:numeric (sql-numeric-compare key value))
                          ((:float4 :float8) (sql-float-compare key value))
                          (otherwise (cond (side (- side))
                                           ((< key scalar) -1)
                                           ((> key scalar) 1)
                                           (t 0))))))
            (when (or (if less-p (minusp order) (plusp order))
                      (and inclusive-p (zerop order)))
              (incf matching-mcv (cdr entry)))))
        (loop for (low high) on (when scalar bounds) while high
              do (cond ((= low high)
                        (when (or (if less-p (< low scalar) (> low scalar))
                                  (and inclusive-p (= low scalar)))
                          (incf full-buckets)))
                       ((if less-p (>= scalar high) (<= scalar low))
                        (incf full-buckets))
                       ((< low scalar high)
                        (let ((distance (if less-p (- scalar low) (- high scalar)))
                              (width (- high low)))
                          (setf partial
                                (if (and (integerp value) (not (eq column-type :numeric)))
                                    (/ (float distance 1.0d0) width)
                                    (float (/ distance width) 1.0d0)))))))
        (+ matching-mcv
           (* (cond (side (if (if less-p (plusp side) (minusp side)) 1.0d0 0.0d0))
                    ((plusp buckets)
                     (min 1.0d0 (max 0.0d0 (+ (/ (+ full-buckets partial) buckets)
                                              (planner-histogram-endpoint-adjustment
                                               statistics bounds scalar less-p inclusive-p buckets)))))
                    (t 0.5d0))
              (max 0.0d0 (- 1.0d0 (pg-column-statistics-null-fraction statistics) mcv-mass))))))))

(defun planner-scalar-bounds-selectivity (table attnum terms)
  "Cost the tightest literal bounds on one scalar column.
As in clausesel.c, combine two sides on the same distribution and add
back the NULL mass excluded by both comparisons."
  (let* ((type (pg-column-type (aref (pg-class-columns table) (1- attnum))))
         (statistics (table-statistics-column table attnum))
         (lower nil) (upper nil)
         (lo nil) (hi nil))
    (unless (planner-scalar-range-type-p type)
      (return-from planner-scalar-bounds-selectivity nil))
    (dolist (term terms)
      (destructuring-bind (column operator value value-type qual parameter) term
        (declare (ignore qual))
        (unless (and (= column attnum) (null parameter)
                     (not (string= operator "="))
                     (planner-scalar-range-types-compatible-p type value-type))
          (return-from planner-scalar-bounds-selectivity nil))
        (let* ((scalar (planner-range-scalar value))
               (lower-p (char= (char operator 0) #\>))
               (prior (if lower-p lo hi)))
          (unless scalar
            (return-from planner-scalar-bounds-selectivity
              (when (and (null (rest terms)) (planner-nonfinite-bound-side value))
                (if (and (string= operator ">")
                         (or (eq value :numeric-nan)
                             (and (floatp value) (sb-ext:float-nan-p value))))
                    0.0d0
                    (planner-scalar-range-selectivity table attnum operator value value-type scalar)))))
          (when (or (null prior)
                    (if lower-p (> scalar prior) (< scalar prior))
                    (and (= scalar prior) (= (length operator) 1)))
            (if lower-p (setf lower term lo scalar) (setf upper term hi scalar))))))
    (flet ((estimate (term scalar)
             (or (planner-scalar-range-selectivity table attnum (second term)
                                                   (third term) (fourth term) scalar)
                 0.333333d0)))
      (cond
        ((and lower upper)
         (progn
           (cond ((> lo hi) 0.0d0)
                 ((= lo hi)
                  (if (= (length (second lower)) (length (second upper)) 2)
                      (planner-equality-selectivity table attnum (third lower))
                      0.0d0))
                 ((null statistics) 0.005d0)
                 (t
                  (let* ((overlap (+ (- (+ (estimate lower lo) (estimate upper hi)) 1.0d0)
                                     (pg-column-statistics-null-fraction statistics)))
                         (residual (unless (pg-column-statistics-histogram-bounds statistics)
                                     (max 0.0d0 (- 1.0d0 (pg-column-statistics-null-fraction statistics)
                                                   (reduce #'+ (pg-column-statistics-most-common-values statistics)
                                                           :key #'cdr :initial-value 0.0d0))))))
                    (min 1.0d0 (+ (max 0.0d0 overlap) (* 0.005d0 (or residual 0.0d0)))))))))
        (lower (estimate lower lo))
        (upper (estimate upper hi))))))

(defun index-range-cost-terms (terms column-type)
  "Estimate stable literal bounds in the planning zone while keeping execution deferred."
  (if (and (eq column-type :timestamptz)
           (some (lambda (term) (eq (first (sixth term)) :const)) terms))
      (mapcar (lambda (term)
                (destructuring-bind (attnum operator value input-type qual runtime) term
                  (if (and (eq (first runtime) :const)
                           (mixed-datetime-index-pair-p column-type input-type))
                      (multiple-value-bind (bound-operator bound)
                          (mixed-datetime-index-bound column-type input-type operator value)
                        (if bound-operator
                            (list attnum bound-operator bound column-type qual nil)
                            term))
                      term)))
              terms)
      terms))

(defun planner-range-page-fraction (table term)
  "Estimate distinct pages for a single literal inequality on the leading key.
Use the ordinary cost_index approximation if too few sampled pages hit.
This estimate informs planning only. It cannot narrow the scan bounds."
  (destructuring-bind (attnum operator value type qual runtime) term
    (declare (ignore type qual))
    (when (and (null runtime) (integerp value))
      (let* ((stats (table-statistics-column table attnum))
             (sample (when stats (pg-column-statistics-page-extrema stats))))
        (when sample
          (destructuring-bind (pages minima maxima) sample
            (let ((hits (cond ((string= operator "<") (count value minima :test #'>))
                              ((string= operator "<=") (count value minima :test #'>=))
                              ((string= operator ">") (count value maxima :test #'<))
                              ((string= operator ">=") (count value maxima :test #'<=))
                              (t 0))))
              (when (>= hits 4)
                (/ (float hits 1d0) pages)))))))))

(defun planner-page-selectivity-floor (table fraction)
  "Every page matching an inequality contains at least one matching TID.
Use the sampled page density when the smaller row reservoir missed the
tail. A later VACUUM can leave more pages than rows."
  (multiple-value-bind (rows pages) (pg-class-reltuples table)
    (if (and pages rows (plusp rows))
        (min 1d0 (/ (* fraction pages) rows))
        0d0)))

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

(defun index-expression-identical-p (stored query)
  "Compare stored routines by OID, arguments and types, ignoring call spelling."
  (labels ((mutable-call-p (node walk)
             (declare (ignore walk))
             (let ((oid (catalog-routine-call-oid node)))
               (when oid
                 (let ((routine (or (getf (cdddr node) :portal-inline-routine)
                                    (sql-stored-routine-by-oid oid))))
                   (not (immutable-index-routine-call-p routine (third node)))))))
           (invalid-omission-p (node walk)
             (declare (ignore walk))
             (let* ((oid (catalog-routine-call-oid node))
                    (binding (and oid (getf (cdddr node) :index-inline-omitted))))
               (and binding (not (current-index-inline-mask (sql-stored-routine-by-oid oid) node binding)))))
           (normalize (node)
             (if (atom node)
                 node
                 (let* ((copy (map-local-expression-operands #'normalize node))
                        (oid (catalog-routine-call-oid copy)))
                   (when oid
                     (setf (second copy) oid)
                     (remf (cdddr copy) :portal-inline-routine)
                     (remf (cdddr copy) :portal-unary-routine-evaluator)
                     (remf (cdddr copy) :portal-unary-routine-length-evaluator)
                     (remf (cdddr copy) :portal-inline-unused-arguments)
                     (remf (cdddr copy) :index-inline-omitted)
                     (remf (cdddr copy) :routine-signature)
                     (remf (cdddr copy) :routine-named-arguments))
                   copy))))
    (if (catalog-expression-uses-routine-p stored)
        (and (not (some-local-plan-expression #'invalid-omission-p stored))
             (not (some-local-plan-expression #'mutable-call-p query))
             (analyzed-expression-identical-p (normalize stored) (normalize query)))
        (analyzed-expression-identical-p stored query))))

(defun index-conjunct-implies-p (query predicate)
  "Recognize exact conjuncts and constant bounds on the same column."
  (or (index-expression-identical-p predicate query)
      (multiple-value-bind (query-attnum query-op query-value query-type parameter)
          (index-comparison-constant query)
        (when (and query-attnum (not parameter) (not (eq query-value +null+)))
          (cond ((and (eq (first predicate) :is-null) (third predicate)
                      (eq (first (second predicate)) :col))
                 (eql query-attnum (second (second predicate))))
                (t
                 (multiple-value-bind (attnum op value type predicate-parameter)
                     (index-comparison-constant predicate)
                   (when (and (eql attnum query-attnum) (not predicate-parameter)
                              (eq type query-type)
                              (member type '(:int2 :int4 :int8 :date :time :timestamp :timestamptz))
                              (integerp value) (integerp query-value))
                     (cond ((string= query-op "=") (eq t (sql-compare op query-value value)))
                           ((and (char= (char op 0) #\>) (char= (char query-op 0) #\>))
                            (or (> query-value value)
                                (and (= query-value value)
                                     (or (= (length query-op) 1) (= (length op) 2)))))
                           ((and (char= (char op 0) #\<) (char= (char query-op 0) #\<))
                            (or (< query-value value)
                                (and (= query-value value)
                                     (or (= (length query-op) 1) (= (length op) 2))))))))))))))

(defun index-predicate-implied-p (predicate conjuncts)
  "Prove each top-level AND term of a stored predicate from a query conjunct."
  (labels ((implied (term)
             (if (eq (first term) :and)
                 (and (implied (second term)) (implied (third term)))
                 (some (lambda (query) (index-conjunct-implies-p query term)) conjuncts))))
    (or (null predicate) (implied predicate))))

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

(defun planner-equality-filter-selectivity (table attnum type equality comparisons)
  "Check the known equality value against any additional bounds on its column."
  (let ((value (third equality)))
    (unless (indexable-equality-value-p value type)
      (return-from planner-equality-filter-selectivity nil))
    (dolist (term comparisons)
      (unless (eq term equality)
        (destructuring-bind (column operator bound bound-type . rest) term
          (declare (ignore column rest))
          (let ((matches
                  (if (string= operator "=")
                      (analyze-statistics-value-equal-p value bound)
                      (progn
                        (unless (planner-scalar-range-types-compatible-p type bound-type)
                          (return-from planner-equality-filter-selectivity nil))
                        (let ((order (compare-3way value bound)))
                          (or (if (char= (char operator 0) #\<) (minusp order) (plusp order))
                              (and (= (length operator) 2) (zerop order))))))))
            (unless matches (return-from planner-equality-filter-selectivity 0.0d0))))))
    (planner-equality-selectivity table attnum value)))

(defun planner-column-filter-selectivity (table attnum terms)
  "Combine predicates on one column before assuming independence across columns."
  (let* ((column (aref (pg-class-columns table) (1- attnum)))
         (type (pg-column-type column))
         (has-null (find :is-null terms :key #'second))
         (has-not-null (find :is-not-null terms :key #'second))
         (comparisons (if (or has-null has-not-null)
                          (remove-if (lambda (term) (keywordp (second term))) terms)
                          terms))
         (equality (find "=" comparisons :key #'second :test #'string=)))
    (cond
      ((and has-null (or has-not-null comparisons)) 0.0d0)
      ((null comparisons)
       (let* ((statistics (table-statistics-column table attnum))
              (null-fraction (cond ((pg-column-notnull column) 0.0d0)
                                   (statistics (pg-column-statistics-null-fraction statistics))
                                   (t 0.005d0))))
         (if has-null null-fraction (- 1.0d0 null-fraction))))
      ((find +null+ comparisons :key #'third) 0.0d0)
      (equality (planner-equality-filter-selectivity table attnum type equality comparisons))
      (t
       (or (planner-scalar-bounds-selectivity table attnum comparisons)
           (let ((term (first comparisons)))
             (when (and (null (rest comparisons))
                        (index-key-value-fits-p (third term) (fourth term) type))
               0.333333d0)))))))

(defun planner-constant-filter-term (qual)
  "Normalize a scalar NULL test or a comparison with a known datum.
Leave parameters, outer references and mixed datetime units to runtime."
  (if (and (eq (first qual) :is-null) (eq (first (second qual)) :col))
      (list (second (second qual)) (if (third qual) :is-not-null :is-null) nil nil qual nil)
      (multiple-value-bind (attnum operator value type parameter) (index-comparison-constant qual)
        (when (and attnum (null parameter))
          (list attnum operator value type qual nil)))))

(defun planner-filter-selectivity (table conjuncts)
  "Estimate supported base predicates, assuming independence across columns."
  (let ((columns (pg-class-columns table))
        (groups nil)
        (selectivity 1.0d0))
    (dolist (qual conjuncts)
      (let* ((term (planner-constant-filter-term qual))
             (attnum (first term)))
        (unless (and attnum (<= 1 attnum (length columns)))
          (return-from planner-filter-selectivity nil))
        (let ((group (assoc attnum groups)))
          (if group (push term (cdr group))
              (push (list attnum term) groups)))))
    (dolist (group groups selectivity)
      (let ((estimate (planner-column-filter-selectivity table (car group) (cdr group))))
        (unless estimate (return-from planner-filter-selectivity nil))
        (setf selectivity (* selectivity estimate))))))

(defun planner-filter-cpu-cost (rows qual-count)
  "Charge PostgreSQL's default operator cost per evaluated conjunct."
  (* 0.0025d0 rows qual-count))

(defun partial-index-residual-conjuncts (path conjuncts)
  "Omit exact routine-backed quals already guaranteed by a partial index.
Use the same bound-call comparison as path admission. Implication beyond an
exact conjunct match remains a runtime filter."
  (let* ((index (and path (eq (select-scan-path-kind path) :index-scan)
                     (select-scan-path-index path)))
         (predicate (and index (pg-index-predicate index))))
    (if (and predicate (catalog-expression-uses-routine-p predicate))
        (let ((guaranteed (where-conjuncts predicate)))
          (remove-if (lambda (qual)
                       (some (lambda (term)
                               (and (catalog-expression-uses-routine-p term)
                                    (index-expression-identical-p term qual)))
                             guaranteed))
                     conjuncts))
        conjuncts)))

(defun select-scan-filter-cost (table path conjuncts)
  "Cost the scan and the separate filter that rechecks its output."
  (multiple-value-bind (total rows startup) (select-scan-path-cost table path)
    (let* ((conjuncts (partial-index-residual-conjuncts path conjuncts))
           (bounds (when conjuncts (where-conjuncts (select-scan-path-qual path))))
           (adjustment (planner-routine-filter-cost-adjustment conjuncts bounds)))
      ;; Use a finite penalty for comparison. EXPLAIN retains its nonfinite policy.
      (values (+ total (planner-filter-cpu-cost rows (length conjuncts))
                 (* rows (or adjustment 1.0d100)))
              rows startup))))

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

(defun gin-query-fits-work-memory-p (query)
  "Posting cursors retain up to one page per token. Check both the
planning setting and the setting at a later Bind."
  (<= (gin-query-workspace-bytes query) (effective-query-work-memory-bytes)))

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

(defun bitmap-limit-fraction (table candidates conjuncts limit)
  "Compare all paths at one output fraction, as in
compare_fractional_path_costs. When the complete filter has no estimate,
use the most selective candidate tree as an upper estimate."
  (when limit
    (let ((bound (loop for path in candidates
                       when (eq (select-scan-path-kind path) :bitmap-heap-scan)
                         minimize (select-scan-path-selectivity path))))
      (when (plusp bound)
        (let ((rows (* (table-row-estimate table)
                       (or (planner-filter-selectivity-with-routines table conjuncts) bound))))
          (when (< limit rows) (/ limit rows)))))))

(defun fractional-scan-cost (total startup fraction)
  (if fraction (+ startup (* fraction (- total startup))) total))

(defun add-index-only-paths (table candidates covering)
  "Use the same bounds and full predicate rechecks as a heap index
scan. Also consider walking a narrow covering index without bounds.
Bitmap candidates have independent inputs and always visit the heap."
  (dolist (index covering candidates)
    (let ((found nil))
      (dolist (path candidates)
        (when (eq index (select-scan-path-index path))
          (setf (select-scan-path-kind path) :index-only-scan found t)))
      (unless found
        (let ((path (index-path-for-range table index nil t)))
          (when path
            (setf (select-scan-path-kind path) :index-only-scan)
            (push path (rest candidates))))))))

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

(defun choose-filtered-scan-path (table indexes conjuncts comparisons
                                  &key (column-offset 0) join-relation-p outer-relations limit covering)
  "Return the best unordered path and its filter cost when already computed."
  (let ((candidates
          (cons (make-select-scan-path :kind :seq-scan)
                (nconc (loop for qual in conjuncts
                             append (index-paths-for-equality table qual column-offset indexes))
                       (when comparisons
                         (loop for index in indexes
                               for path = (when (pg-index-valid-p index)
                                            (index-path-for-range table index comparisons nil
                                                                  (unless join-relation-p conjuncts)))
                               when path collect path))
                       (unless (or join-relation-p (null conjuncts))
                         (nconc (expression-index-equality-paths table conjuncts indexes)
                                (lossy-index-paths table indexes conjuncts)
                                (unless outer-relations (bitmap-combinations table indexes conjuncts))))))))
    (when covering (add-index-only-paths table candidates covering))
    (when outer-relations
      (dolist (path (rest candidates))
        (let ((range (select-scan-path-range path)))
          (when range
            (setf (select-index-range-loop-count range)
                  (lateral-index-loop-count range outer-relations))))))
    (cond
      ((null (rest candidates)) (first candidates))
      ((and (not join-relation-p) conjuncts)
       (let ((best nil) (best-cost nil)
                        (fraction (bitmap-limit-fraction table candidates conjuncts limit)))
         (flet ((consider (path)
                  (multiple-value-bind (total rows startup) (select-scan-filter-cost table path conjuncts)
                    (declare (ignore rows))
                    (let ((cost (fractional-scan-cost total startup fraction)))
                      (when (or (null best-cost) (< cost best-cost))
                        (setf best path best-cost cost))))))
           (mapc #'consider candidates)
           ;; A Boolean bitmap already has its own startup and
           ;; lossification comparison. Consider a single range only
           ;; where no such plan or cheaper streaming path was found.
           (when (and (eq (select-scan-path-kind best) :seq-scan) (not limit) (not outer-relations)
                      (not (find :bitmap-heap-scan candidates :key #'select-scan-path-kind)))
             (loop with pages = (table-page-estimate table)
                   for path in (rest candidates)
                   for bitmap = (index-range-bitmap-path path)
                   when (and bitmap
                             (< (planner-random-heap-page-estimate
                                 pages (* (table-row-estimate table) (select-scan-path-selectivity path)))
                                pages))
                     do (consider bitmap))))
         (values best best-cost)))
      (t (choose-cheapest-select-path table candidates)))))

(defun planner-order-expression (entry targets)
  "Resolve an ORDER BY alias or ordinal to its analyzed target expression."
  (let ((expression (car entry)))
    (if (eq (first expression) :sort-output)
        (getf (nth (1- (second expression)) targets) :expr)
        expression)))

(defun aggregate-source-demand-p (descriptor)
  "These descriptors enumerate every source expression used by the aggregate."
  (let ((kind (getf descriptor :kind)))
    (and (member kind '(:count :count-expr :sum :avg :min :max :array-agg))
         (or (eq kind :count) (getf descriptor :input)))))

(defun aggregate-input-expressions (descriptor)
  "All expressions evaluated against source rows before grouping."
  (remove nil (list* (getf descriptor :input) (getf descriptor :aggregate-filter)
                     (getf (getf descriptor :aggregate-sort) :order-inputs))))

(defun index-only-scan-demand (table prepared)
  "Collect every heap attribute this scan may consume, including filter
rechecks and unprojected sort keys. Unknown consumers require a heap
row. Like check_index_only, return a proof even for an empty demand."
  (when (and (getf prepared :targets)
             (not (or (getf prepared :joins) (getf prepared :windows)
                      (getf prepared :set-functions) (getf prepared :sublinks)
                      (getf prepared :distinct-on-indices))))
    (let ((slots nil)
          (targets (getf prepared :targets))
          (width (length (pg-class-columns table))))
      (labels ((record (slot)
                 (when (and (integerp slot) (<= 1 slot width))
                   (pushnew slot slots)
                   t))
               (walk (expr) (walk-toast-demand-expression expr #'record :select))
               (aggregate (descriptor)
                 (and (aggregate-source-demand-p descriptor)
                      (every #'walk (aggregate-input-expressions descriptor)))))
        (declare (dynamic-extent #'record #'walk #'aggregate))
        (when (and (or (null (getf prepared :where)) (walk (getf prepared :where)))
                   (if (getf prepared :aggregate-p)
                       (and (every #'walk (getf prepared :group-keys))
                            (= (getf prepared :aggregate-count 0) (length (getf prepared :aggregates)))
                            (every #'aggregate (getf prepared :aggregates)))
                       (and (every (lambda (target) (walk (getf target :expr))) targets)
                            (every (lambda (entry) (walk (planner-order-expression entry targets)))
                                   (getf prepared :order)))))
          (cons table slots))))))

(defun planner-visible-fraction (table pages)
  "Scale the last VACUUM or ANALYZE count to today's heap extent.
Only execution may use the actual VM bit to authorize a return."
  (min 1.0d0 (/ (or (fourth (current-vacuum-page-estimate table)) 0) (float pages 1.0d0))))

(defun index-only-capable-p (index)
  "Check the index metadata shared by path selection and scan startup.
Heap visibility still requires a registered snapshot and a live read lease."
  (and (btree-index-p index) (usable-plain-index-p index)
       (pg-index-relfilenode index)
       (member (pg-index-leaf-format index) '(:key-v1 :tuple-v1))))

(defun covering-scan-indexes (table prepared indexes)
  "Plain B-tree returnability applies to a registered primary scan,
never to a candidate set that outlives its original index descent.
A zero all-visible estimate changes the cost, not eligibility. The executor
checks each VM bit and falls back to the heap for a miss."
  (when (and *wal-ready* (not (recovery-in-progress-p))
             (not (equal "off" (session-extra-setting-value "enable_indexonlyscan"))))
    (let ((demand (index-only-scan-demand table prepared)))
      (when demand
        (loop for index in indexes
              when (and (index-only-capable-p index)
                        (subsetp (cdr demand) (index-attribute-specifications index)))
                collect index)))))

(defun index-order-column (entry targets)
  (second (planner-column-reference (planner-order-expression entry targets))))

(defun index-order-column-nonnull-p (table attnum type comparisons)
  (or (pg-column-notnull (elt (pg-class-columns table) (1- attnum)))
      (some (lambda (term)
              (and (= (first term) attnum)
                   (index-comparison-usable-p term type)))
            comparisons)))

(defun copy-path-for-index-order (path)
  "Give SATISFY-INDEX-ORDER private direction flags while sharing immutable
bounds and quals. A shallow path copy alone would alter the original scan."
  (let ((copy (copy-select-scan-path path)))
    (setf (select-scan-path-range copy) (copy-select-index-range (select-scan-path-range path)))
    copy))

(defun satisfy-index-order (table path order targets comparisons)
  "Mark PATH ordered only when its fixed prefix and physical suffix prove ORDER."
  (let* ((index (select-scan-path-index path))
         (range (select-scan-path-range path))
         (columns (pg-index-columns index))
         (types (index-types index table))
         (prefix-size (select-index-range-equality-count range))
         (fixed (subseq columns 0 prefix-size))
         (required (remove-if (lambda (entry) (member (index-order-column entry targets) fixed))
                              order))
         (backward-p (order-descending-p (cdr (first required)))))
    (when (and (<= (length required) (- (length columns) prefix-size))
               (loop for entry in required
                     for attnum in (nthcdr prefix-size columns)
                     for type in (nthcdr prefix-size types)
                     always (and (eql attnum (index-order-column entry targets))
                                 (eql (order-descending-p (cdr entry)) backward-p)
                                 (member type '(:int2 :int4 :int8 :date :time :timestamp :timestamptz
                                                :numeric :text :varchar :bytea :bit :varbit :pg-lsn :xid8 :oid8 :pg-lsn-array :xid8-array :oid8-array))
                                 ;; Forward is NULLS FIRST and reverse is NULLS LAST.
                                 ;; SQL's defaults are the opposite in each direction.
                                 (or (member (cdr entry) '(:asc-nulls-first :desc-nulls-last))
                                     (index-order-column-nonnull-p table attnum type comparisons)))))
      (setf (select-index-range-ordered-p range) t
            (select-index-range-backward-p range) backward-p)
      path)))

(defun ordered-select-scan-cost (table path limit residual-p conjuncts)
  (multiple-value-bind (total rows startup) (select-scan-filter-cost table path conjuncts)
    (fractional-scan-cost total startup (and (not residual-p) (< limit rows) (/ limit rows)))))

(defconstant +select-index-tid-bytes+ 6)

(defconstant +select-index-tid-chunk-size+ 256)

(defconstant +select-index-tid-chunk-bytes+
  (* +select-index-tid-chunk-size+ +select-index-tid-bytes+))

(defun unbounded-ordered-index-cost (table path conjuncts correlation)
  "Charge the index walk and the unread TID tail that a bounded Execute may detach.
Also charge heap-page switches beyond the shared buffer page estimate. The
executor reuses only consecutive TIDs on a page, so an uncorrelated scan can
switch pages for almost every row even when all pages fit in shared buffers."
  (let* ((selectivity (select-scan-path-selectivity path))
         (rows (select-scan-path-row-estimate table path))
         (pages (table-page-estimate table))
         (distinct-pages (planner-random-heap-page-estimate pages rows))
         ;; A generic runtime range can visit the whole heap. Do not rely on
         ;; its default selectivity to predict page switches in a long scan.
         (switch-rows (if (select-index-range-runtime-terms (select-scan-path-range path))
                          (table-row-estimate table)
                          rows))
         (extra-switches (* (- 1.0d0 (* correlation correlation))
                            (max 0 (- switch-rows distinct-pages))))
         (index-pages (planner-relation-pages (pg-index-relfilenode (select-scan-path-index path))))
         (tid-bytes (+ (* rows +select-index-tid-bytes+)
                       (* 5 (ceiling rows +select-index-tid-chunk-size+)))))
    (+ (select-scan-filter-cost table path conjuncts)
       (if (eq (select-scan-path-kind path) :index-only-scan)
           (* 0.25d0 extra-switches (- 1.0d0 (planner-visible-fraction table pages)))
           (+ (* index-pages selectivity) (* 0.25d0 extra-switches)))
       (* 0.0025d0 rows)
       (* 2 (ceiling tid-bytes 8192)))))

(defun ordered-scan-cost-threshold (table input conjuncts limit candidate-cost)
  "Return the cost to beat for the first ordered candidate. Sorting only
adds cost, so the input cost alone suffices when the candidate beats it."
  (if (<= candidate-cost input)
      input
      (let ((rows (* (table-row-estimate table)
                     (or (planner-filter-selectivity-with-routines table conjuncts) 1.0d0))))
        (nth-value 2 (explain-sort-cost input rows (if limit (min rows limit) rows) table)))))

(defun choose-index-path-for-order (table fallback order &key conjuncts targets limit input-cost covering
                                                           (indexes (table-indexes table))
                                                           (comparisons (index-range-comparisons conjuncts 0)))
  "Compare an index that supplies ORDER with scanning FALLBACK and sorting."
  (let ((best fallback)
        (cost nil))
    (dolist (index indexes best)
      (let ((correlation (unless limit (planner-index-key-correlation table index))))
        (when (and (pg-index-valid-p index) (or limit correlation))
          ;; The unordered choice already owns a costed range for the
          ;; same WHERE. Runtime ranges can carry lateral loop estimates.
          (let* ((range (and (eq index (select-scan-path-index fallback))
                             (select-scan-path-range fallback)))
                 (path (if (and range (null (select-index-range-runtime-terms range)))
                           (copy-path-for-index-order fallback)
                           (index-path-for-range table index comparisons t conjuncts))))
            (when (and path (satisfy-index-order table path order targets comparisons))
              (when (member index covering) (setf (select-scan-path-kind path) :index-only-scan))
              (let* ((bounds (where-conjuncts (select-scan-path-qual path)))
                     (residual-p (some (lambda (qual) (not (member qual bounds :test #'eq)))
                                       (partial-index-residual-conjuncts path conjuncts)))
                     (candidate-cost (if limit
                                         (ordered-select-scan-cost table path limit residual-p conjuncts)
                                         (unbounded-ordered-index-cost table path conjuncts correlation))))
                (unless cost
                  (let ((input (or input-cost (select-scan-filter-cost table fallback conjuncts))))
                    (setf cost (ordered-scan-cost-threshold table input conjuncts limit candidate-cost))))
                (when (<= candidate-cost cost)
                  (setf best path cost candidate-cost))))))))))

(defun aggregate-index-order (descriptor)
  "Return the index-order request for a non-DISTINCT aggregate with integer column keys."
  ;; The index shortcut removes the transition sort. Ordered-set finalizers
  ;; need the sorted transition even when a scan can already supply the order.
  (when (or (member (getf descriptor :kind) '(:mode :percentile-disc :percentile-cont))
            (hypothetical-aggregate-kind-p (getf descriptor :kind)))
    (return-from aggregate-index-order nil))
  (let* ((sort (getf descriptor :aggregate-sort))
         (keys (getf sort :keys))
         (inputs (append (aggregate-collation-inputs (getf descriptor :kind) (getf descriptor :input))
                         (getf sort :order-inputs))))
    (when (and keys (null (getf sort :distinct-width)))
      (loop for (slot type direction) in keys
            for expression = (nth slot inputs)
            unless (and (eq (first expression) :col) (member type '(:int2 :int4 :int8)))
              do (return nil)
            collect (cons expression direction)))))

(defun shared-aggregate-index-order (descriptors)
  "Find an index order that supplies every requested aggregate order.
A longer order serves any aggregate whose keys form a prefix of that order."
  (let ((shared nil))
    (dolist (descriptor descriptors shared)
      (let ((order (aggregate-index-order descriptor)))
        (unless order (return nil))
        (let ((shared-length (length shared))
              (order-length (length order)))
          (unless (loop for left in shared for right in order always (equal left right))
            (return nil))
          (when (> order-length shared-length)
            (setf shared order)))))))

(defun select-scan-order-request (prepared)
  "Return usable ordering keys, target references and early-stop limit."
  (when (getf prepared :aggregate-p)
    (return-from select-scan-order-request
      (unless (getf prepared :group-keys)
        (shared-aggregate-index-order (getf prepared :aggregates)))))
  (let ((order (getf prepared :order))
        (limit (getf prepared :limit)))
    (when (and (or order limit) (not (getf prepared :with-ties-p))
               (or (null limit) (typep limit '(integer 1))) (not (getf prepared :offset))
               (not (or (getf prepared :distinct) (getf prepared :has-having)
                        (getf prepared :windows) (getf prepared :set-functions))))
      (values order (getf prepared :targets) limit))))

(defun choose-select-scan-path (table prepared &key (column-offset 0 join-relation-p) outer-relations)
  "Resolve visible indexes and restrictions once for both scan and ordering choices.
COLUMN-OFFSET maps join Vars back to this relation. OUTER-RELATIONS supplies
the immediate parent of a dependent LATERAL scan."
  (let ((indexes (table-indexes table)))
    (unless indexes (return-from choose-select-scan-path (make-select-scan-path :kind :seq-scan)))
    (multiple-value-bind (order targets limit)
        (unless join-relation-p (select-scan-order-request prepared))
      (let* ((conjuncts (where-conjuncts (getf prepared :where)))
             (covering (unless (or join-relation-p outer-relations)
                         (covering-scan-indexes table prepared indexes)))
             (ranges-p (index-range-comparisons-needed-p indexes conjuncts))
             (comparisons (when (or order ranges-p) (index-range-comparisons conjuncts column-offset))))
        (multiple-value-bind (fallback input-cost)
            (choose-filtered-scan-path table indexes conjuncts (when ranges-p comparisons)
                                       :column-offset column-offset :join-relation-p join-relation-p
                                       :outer-relations outer-relations :covering covering :limit (unless order limit))
          (if order
              (choose-index-path-for-order table fallback order :targets targets :limit limit
                                                                :conjuncts conjuncts :input-cost input-cost
                                                                :indexes indexes :covering covering :comparisons comparisons)
              fallback))))))

(defun select-path-description (table path)
  (case (select-scan-path-kind path)
    ((:index-scan :index-only-scan)
     (format nil "Index~:[~; Only~] Scan using ~a on ~a"
             (eq :index-only-scan (select-scan-path-kind path))
             (pg-index-name (select-scan-path-index path))
             (pg-class-name table)))
    (:seq-scan
     (format nil "Seq Scan on ~a" (pg-class-name table)))
    (:result "Result")))
