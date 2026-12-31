;;;; Compare join strategies and estimate cardinality, spill and residual work.

(in-package #:pg)

(defun estimate-hash-build-bytes (table rows)
  "Estimate retained SQL row bytes without fetching or detoasting tuples."
  (let* ((statistics (pg-class-statistics table))
         (width (or (and statistics (pg-table-statistics-average-tuple-bytes statistics))
                    (ceiling (* +blcksz+ (table-page-estimate table)) (max 1 rows))))
         (toast (pg-class-toast table)))
    ;; Charge the hash entry, record and row-vector overhead, and one relation's
    ;; origin and presence. Heap and TOAST bytes approximate decoded values,
    ;; which can be larger for compressed or boxed data.
    (+ (* rows (+ width +hash-join-entry-overhead-bytes+ 64 64 16))
       (if toast (* +blcksz+ (buf-nblocks (pg-toast-relfilenode toast))) 0))))

(defun hash-join-estimated-spill-pages (build-bytes left-bytes right-bytes preserve-probe-p)
  "Estimate sequential spill work when the retained build exceeds work_mem."
  (when (> build-bytes
           (hash-join-initial-build-memory (effective-query-work-memory-bytes) preserve-probe-p))
    (ceiling (+ left-bytes right-bytes) +blcksz+)))

(defconstant +hash-join-input-cpu-cost+ 0.02d0)

(defconstant +join-pair-cpu-cost+ 0.01d0)

(defun join-key-endpoints (table column)
  "Include common values outside the sampled histogram, as in mergejoinscansel.
The histogram stores scalar bounds but common values retain their SQL types."
  (let* ((stats (table-statistics-column table column))
         (bounds (and stats (pg-column-statistics-histogram-bounds stats))))
    (when bounds
      (let ((low (first bounds)) (high (car (last bounds))))
        (dolist (entry (pg-column-statistics-most-common-values stats))
          (let ((key (planner-range-scalar (car entry))))
            (setf low (min low key) high (max high key))))
        (values low high)))))

(defun merge-index-scan-fraction (left column right attnum type)
  "Estimate how much of the forward index reaches the largest preserved key."
  (let ((maximum (nth-value 1 (join-key-endpoints left column))))
    (when maximum
      (planner-scalar-range-selectivity right attnum "<=" maximum type))))

(defun cost-index-merge-path (left right probe column attnum fraction)
  "Compare sorted preserved rows and one forward scan with repeated descents.
Charge sort spill and duplicate replay. Give the loop credit for repeated
keys as though it could retain every completed result."
  (let* ((index (select-scan-path-index probe))
         (rows (table-row-estimate left))
         (inner (table-row-estimate right))
         (groups (explain-column-groups left column rows))
         (distinct (explain-column-groups right attnum inner))
         (pages (max 1 (planner-relation-pages (pg-index-relfilenode index))))
         (selectivity (select-scan-path-selectivity probe))
         (ordered (make-select-scan-path :kind :index-scan :index index :selectivity 1.0d0
                                         :range (make-select-index-range :ordered-p t :equality-count 0
                                                                         :lower (make-btree-scan-bound
                                                                                 :prefix (encode-index-key (list +null+) (index-types index right))
                                                                                 :inclusive-p nil)))))
    (when (and groups distinct (plusp inner) (plusp rows))
      (multiple-value-bind (cost ignored startup) (select-scan-path-cost right ordered)
        (declare (ignore ignored))
        (let* ((scan (+ startup (* fraction (+ (- cost startup) pages (* 0.005d0 inner)))))
               (sort (nth-value 2 (explain-sort-cost 0.0d0 rows rows left)))
               (matches (/ (* rows inner) (max groups distinct)))
               (output (max rows matches))
               (replay (* 0.01d0 (- rows groups)))
               (merge (+ sort scan replay (* 0.0025d0 (+ rows (* fraction inner) (max 0 (- matches rows))))
                         (* 0.01d0 output)))
               (probes (repeated-index-scan-cost inner (table-page-estimate right) pages
                                                 (max 1 (ceiling (log pages 100)))
                                                 selectivity (* inner selectivity) groups))
               (loop-cost (+ (* groups probes) (* 0.0125d0 output))))
          ;; In cache, ordered scans still decode and check heap rows
          ;; skipped between keys. Charge a tuple for each repeated
          ;; preserved row copied to replay storage. Compare both
          ;; with the binary searches saved per distinct probe.
          (when (and (< merge loop-cost)
                     (< (+ replay (* 0.0175d0 (max 0 (- (* fraction inner) (* groups inner selectivity)))))
                        (* 0.0025d0 groups (ceiling (log (max 2 inner) 2d0)))))
            (setf (select-scan-path-merge ordered)
                  (list :left-slot (1- column) :right-slot (1- attnum)
                        :preserved-rows (ceiling rows) :rows (round output) :run-cost (- merge sort startup)))
            ordered))))))

(defun resident-key-build-bytes (left rows type limit)
  "Price the executor's initial table including alignment for boxed keys.
Reject estimates requiring another batch or more rows than array slots."
  (when (>= limit 8192)
    (if (> (* rows (hash-join-row-charge #() nil nil)) limit)
        (multiple-value-bind (size buckets charge) (compact-hash-layout limit rows)
          (declare (ignore buckets))
          (let ((bytes (+ charge (* rows (case type ((:int8 :uuid) 32) (otherwise 0))))))
            (when (and (< rows size) (<= bytes limit)) bytes)))
        (let ((bytes (estimate-hash-build-bytes left rows)))
          (when (<= bytes limit) bytes)))))

(defun index-probe-overlap (left right attnum)
  "Discount probes beyond the sampled index endpoints. Such misses can
reuse the boundary leaf and require no heap fetch. Without a scalar
histogram use the full probe count."
  (multiple-value-bind (low high) (join-key-endpoints right attnum)
    (if low
        (let ((type (pg-column-type (aref (pg-class-columns right) (1- attnum)))))
          (max 0d0 (- (planner-scalar-range-selectivity left 1 "<=" high type)
                      (planner-scalar-range-selectivity left 1 "<" low type))))
        1d0)))

(defun resident-key-hash-path (left right type attnum)
  "Compare a resident build with repeated parameterized B-tree lookups.
Even ordered probes pay descent CPU on cached pages. As in btcostestimate,
charge each estimated overlapping search, including the second before
direct memo admission.
The second value discounts correlated work only when deciding whether
to bypass the ordered merge alternative for UUIDs."
  (let* ((rows (table-row-estimate left))
         (inner (table-row-estimate right))
         (groups (explain-column-groups left 1 rows))
         (stats (table-statistics-column left 1))
         (corr (and stats (pg-column-statistics-correlation stats)))
         (limit (hash-join-initial-build-memory (effective-query-work-memory-bytes) nil)))
    (when (and groups corr (< rows inner) (> (* rows inner) (* 64 (+ rows inner)))
               (not *datum-origin-capture*)
               (every (lambda (col) (member (pg-column-type col) '(:int2 :int4 :int8 :uuid)))
                      (pg-class-columns right)))
      (let* ((probes (* (index-probe-overlap left right attnum) (min rows (* groups 2))))
             (lookup (* probes (+ 0.015d0 (index-descent-cpu-cost inner 1))))
             ;; One tuple plus a hash operation per build row. The fixed
             ;; probe scan checks the hash and bucket before decoding hits.
             (hash-cost (+ (* 0.0125d0 rows) (* 0.015d0 inner))))
        (when (> lookup hash-cost)
          (let ((bytes (resident-key-build-bytes left rows type limit)))
            (when bytes
              (values (make-select-scan-path :kind :seq-scan :hash-build-bytes bytes)
                      (> (* lookup (- 1d0 (* corr corr))) hash-cost)))))))))

(defun choose-index-join-alternative (prepared paths)
  "Consider a simple LEFT equality with an existing parameterized B-tree.
A partial result may prefer cheap startup. Keep that choice for bounded queries."
  (let* ((relations (getf prepared :relations))
         (joins (getf prepared :joins))
         (join (first joins))
         (probe (second paths))
         (index (and probe (select-scan-path-index probe)))
         (outer (and index (select-scan-path-parameter-expr probe))))
    (when (and outer (= (length relations) 2) (= (length joins) 1)
               (eq (getf join :type) :left) (not (getf join :lateral-dependent))
               (eq (first (third (getf join :qual))) :col)
               (eq (first (fourth (getf join :qual))) :col)
               (not (pg-index-predicate index))
               (eq (select-scan-path-kind (first paths)) :seq-scan)
               (not (or (getf prepared :limit) (getf prepared :offset) (getf prepared :where)))
               (every (lambda (r) (and (getf r :table) (not (getf r :virtual-p))
                                       (not (getf r :row-source)))) relations))
      (let* ((left (getf (first relations) :table))
             (right (getf (second relations) :table))
             (column (second outer))
             (attnum (first (pg-index-columns index)))
             (type (expr-type outer))
             (right-type (first (index-types index right))))
        (flet ((hash-path ()
                 (when (and (= 1 (length (pg-class-columns left)))
                            (member type '(:int2 :int4 :int8 :uuid))
                            (common-hash-join-key-type type right-type))
                   (resident-key-hash-path left right type attnum)))
               (merge-path ()
                 (when (and (member type '(:int2 :int4 :int8 :date :time :timestamp :timestamptz :uuid))
                            (planner-scalar-range-types-compatible-p right-type type)
                            (not (eq right-type :numeric)))
                   (let ((fraction (merge-index-scan-fraction left column right attnum type)))
                     (when fraction
                       (cost-index-merge-path left right probe column attnum fraction))))))
          ;; Sorting scattered UUIDs requires full-width comparisons. Give
          ;; a resident build first refusal when correlation favors hashing.
          (if (eq type :uuid)
              (multiple-value-bind (hash bypass-merge-p) (hash-path)
                (if bypass-merge-p hash (or (merge-path) hash)))
              (or (merge-path) (hash-path))))))))

(defun explain-equality-join-mcv-selectivity (left-stats right-stats left-mcv right-mcv)
  "Combine exact common-value matches and C's residual eqjoinsel_inner estimate."
  (let ((matches 0) (matched-product 0.0d0)
                    (left-unmatched 0.0d0)
                    (right-unmatched
                      (loop for (value . frequency) in right-mcv
                            unless (assoc value left-mcv :test #'analyze-statistics-value-equal-p) sum frequency)))
    (dolist (entry left-mcv)
      (let ((match (assoc (car entry) right-mcv :test #'analyze-statistics-value-equal-p)))
        (if match
            (progn (incf matches)
                   (incf matched-product (* (cdr entry) (cdr match))))
            (incf left-unmatched (cdr entry)))))
    (flet ((residual (stats common)
             (max 0.0d0 (- 1.0d0 (pg-column-statistics-null-fraction stats)
                           (reduce #'+ common :key #'cdr :initial-value 0.0d0))))
           (contribution (unmatched other-unmatched residual other-residual other-distinct other-common)
             (+ (if (> other-distinct other-common)
                    (/ (* unmatched other-residual) (- other-distinct other-common))
                    0.0d0)
                (if (> other-distinct matches)
                    (/ (* residual (+ other-residual other-unmatched)) (- other-distinct matches))
                    0.0d0))))
      (let ((left-residual (residual left-stats left-mcv))
            (right-residual (residual right-stats right-mcv)))
        (min 1.0d0
             (+ matched-product
                (min (contribution left-unmatched right-unmatched left-residual right-residual
                                   (pg-column-statistics-distinct-count right-stats) (length right-mcv))
                     (contribution right-unmatched left-unmatched right-residual left-residual
                                   (pg-column-statistics-distinct-count left-stats) (length left-mcv)))))))))

(defun base-scan-through-filters (node)
  "Recognize an input with unchanged base-table column numbering."
  (loop while (eq (first node) :filter) do (setf node (third node)))
  (when (member (first node) '(:seq-scan :index-scan)) node))

(defun planner-join-distinct-estimate (statistics rows table)
  "Use C's default distinct count, capped by a known input cardinality."
  (max 1 (if statistics
             (pg-column-statistics-distinct-count statistics)
             (min 200 (or rows (table-row-estimate table))))))

(defun planner-equality-key-pairs (join hash-keys)
  "Normalize cross-input equalities into distinct pairs of slots or input expressions.
Left slots address the possibly reordered environment, right slots the
local input. Hash candidates use only the proven keys. Other callers require every ON
term to be an equality before estimating matches from the key distribution."
  (if hash-keys
      (loop with pairs = nil
            for left across (first hash-keys) for right across (second hash-keys)
            do (pushnew (cons left right) pairs :test #'equal)
            finally (return (nreverse pairs)))
      (loop with pairs = nil
            for term in (where-conjuncts (getf join :qual))
            for offsets = (equality-join-key-offsets join term #'common-hash-join-key-type)
            unless offsets return nil
              do (pushnew offsets pairs :test #'equal)
            finally (return (nreverse pairs)))))

(defun planner-key-match-fraction (left-stats right-stats left-rows right-rows left-table right-table)
  "Use eqjoinsel_inner's matched MCVs or its non-NULL distinct-count estimate."
  (let ((left-mcv (when left-stats (pg-column-statistics-most-common-values left-stats)))
        (right-mcv (when right-stats (pg-column-statistics-most-common-values right-stats))))
    (if (and left-mcv right-mcv)
        (explain-equality-join-mcv-selectivity left-stats right-stats left-mcv right-mcv)
        (/ (* (if left-stats (- 1.0d0 (pg-column-statistics-null-fraction left-stats)) 1.0d0)
              (if right-stats (- 1.0d0 (pg-column-statistics-null-fraction right-stats)) 1.0d0))
           (max (planner-join-distinct-estimate left-stats left-rows left-table)
                (planner-join-distinct-estimate right-stats right-rows right-table))))))

(defun explain-equality-join-selectivity (join left right relations &optional left-rows right-rows require-statistics-p
                                                                      (pairs (planner-equality-key-pairs join nil)))
  "Combine key selectivities as in clauselist_selectivity without joint statistics.
Keep base statistics for implied equalities as PostgreSQL does. A noninteger key
denotes a computed operand without statistics. Use the default distinct
count for that side while retaining statistics for a bare column opposite it."
  (let* ((left-scan (and pairs (base-scan-through-filters left)))
         (right-scan (and pairs (base-scan-through-filters right)))
         (left-relation (when left-scan (nth (second left-scan) relations)))
         (right-relation (when right-scan (nth (second right-scan) relations)))
         (left-table (getf left-relation :table))
         (right-table (getf right-relation :table)))
    (when (and left-table right-table)
      (let ((base (if (getf join :reordered) (getf left-relation :offset 0) 0))
            (fraction 1.0d0))
        (loop for (a . b) in pairs
              for left-stats = (when (and (integerp a) (or (eq (first left) :seq-scan) (implied-equality-filter-p left)))
                                 (table-statistics-column left-table (- (1+ a) base)))
              for right-stats = (when (and (integerp b) (or (eq (first right) :seq-scan) (implied-equality-filter-p right)))
                                  (table-statistics-column right-table (1+ b)))
              do (when (and require-statistics-p (not (and left-stats right-stats)))
                   (return-from explain-equality-join-selectivity nil))
                 (setf fraction (* fraction (planner-key-match-fraction
                                             left-stats right-stats left-rows right-rows left-table right-table))))
        fraction))))

(defun explain-join-row-estimate (join left-rows right-rows matches)
  "Apply calc_joinrel_size_estimate's preserved-side floor after all ON terms."
  (max (case (getf join :type)
         (:left left-rows)
         (:right right-rows)
         (:full (max left-rows right-rows))
         (otherwise 1))
       (round matches)))

(defun explain-join-qual-estimates (node relations outer-rows inner-rows)
  "Return candidate selectivity, residual selectivity and cost per candidate.
Hash keys restrict candidates before the filter runs. Nested loops evaluate
every comparison on the Cartesian product. Decline an unknown nested-loop
term because no other predicate bounds its candidates."
  (let* ((join (second node))
         (keys (getf join :hash-keys))
         (qual (getf join :qual))
         (terms (where-conjuncts (if keys (getf join :hash-residual qual) qual)))
         (pairs (when keys (planner-equality-key-pairs join keys))) (factor 1.0d0) (units 0))
    (flet ((match-fraction (offsets)
             (when offsets
               (explain-equality-join-selectivity
                join (third node) (fourth node) relations outer-rows inner-rows nil offsets))))
      (dolist (term terms)
        ;; Combine distinct bare keys once. Computed comparisons and
        ;; disjunctions restrict the output only after candidate selection.
        (let ((pair (unless keys (equality-join-key-offsets join term #'common-hash-join-key-type))))
          (cond (pair (pushnew pair pairs :test #'equal) (incf units))
                ((and (eq (first term) :bool) (eq (second term) t)))
                (t
                 (multiple-value-bind (fraction cost)
                     (explain-boolean-qual-estimates term join #'match-fraction)
                   (cond (fraction (incf units cost) (setf factor (* factor fraction)))
                         ((not keys) (return-from explain-join-qual-estimates nil))))))))
      (let* ((fraction (match-fraction pairs))
             (calls (explain-stored-scalar-cost (list qual)))
             (cost (when calls (+ (* units 0.0025d0) calls))))
        (cond (keys (values (or fraction 0.01d0) factor cost))
              ((or fraction (null pairs))
               (values 1.0d0 (* factor (or fraction 1.0d0)) cost)))))))

(defun hash-input-expression-cost (keys rows)
  "Charge computed hash operands on input rows, before candidate filtering."
  (* rows 0.0025d0
     (loop for key across keys unless (integerp key)
           sum (or (scalar-expression-cost-units key) 1))))

(defun explain-hash-join-estimates (node outer inner relations)
  "Estimate input, hash and match work, including spill before the first output."
  (let* ((join (second node))
         (outer-rows (plan-node-metadata-estimated-rows outer))
         (inner-rows (plan-node-metadata-estimated-rows inner))
         (outer-cost (plan-node-metadata-estimated-cost outer))
         (inner-cost (plan-node-metadata-estimated-cost inner)))
    (when (and outer-rows inner-rows)
      (multiple-value-bind (selectivity filter-factor filter-cost)
          (explain-join-qual-estimates node relations outer-rows inner-rows)
        (let* ((candidates (* outer-rows inner-rows selectivity))
               (rows (explain-join-row-estimate join outer-rows inner-rows (* candidates filter-factor)))
               (spill-pages (getf join :hash-spill-pages)))
          (if (and outer-cost inner-cost filter-cost)
              (let* ((keys (getf join :hash-keys))
                     (outer-hash (hash-input-expression-cost (first keys) outer-rows))
                     (inner-hash (hash-input-expression-cost (second keys) inner-rows))
                     (input-cost (+ outer-cost inner-cost outer-hash inner-hash
                                    (* +hash-join-input-cpu-cost+ (+ outer-rows inner-rows))))
                     (build-left-p (getf join :build-left-p))
                     (probe (if build-left-p inner outer))
                     (build-cost (if build-left-p outer-cost inner-cost))
                     (build-rows (if build-left-p outer-rows inner-rows)))
                (values rows
                        (if spill-pages
                            (+ input-cost spill-pages)
                            (+ build-cost (if build-left-p outer-hash inner-hash) (* +hash-join-input-cpu-cost+ build-rows)
                               (or (plan-node-metadata-estimated-startup-cost probe) 0.0d0)))
                        (+ input-cost (* 2 (or spill-pages 0))
                           (* (+ +join-pair-cpu-cost+ filter-cost) (max 1 (round candidates))))))
              rows))))))

(defun explain-nested-loop-estimates (node outer inner relations)
  "Estimate independent nested loops with Cartesian, comparison or routine predicates."
  (let* ((join (second node))
         (right (fourth node))
         (outer-rows (plan-node-metadata-estimated-rows outer))
         (inner-rows (plan-node-metadata-estimated-rows inner)))
    (when (and outer-rows inner-rows
               (member (getf join :type) '(:inner :cross :left))
               (not (physical-join-rescans-inner-p join right)))
      (multiple-value-bind (candidate-factor selectivity filter-cost)
          (explain-join-qual-estimates node relations outer-rows inner-rows)
        (when selectivity
          (let* ((candidates (* outer-rows inner-rows candidate-factor))
                 (rows (explain-join-row-estimate join outer-rows inner-rows (* candidates selectivity)))
                 (relation (when (member (first right) '(:seq-scan :index-scan))
                             (nth (second right) relations)))
                 (outer-total (plan-node-metadata-estimated-cost outer)))
            (if (and outer-total filter-cost (plan-node-metadata-estimated-cost inner)
                     (getf relation :table) (getf relation :path))
                (values rows
                        (+ (plan-node-metadata-estimated-startup-cost outer)
                           (plan-node-metadata-estimated-startup-cost inner))
                        (+ outer-total
                           (nested-loop-inner-path-cost (getf relation :table) (getf relation :path) outer-rows)
                           (* (+ +join-pair-cpu-cost+ filter-cost) candidates)))
                rows)))))))
