;;;; Scan and sort costs shared by path selection and EXPLAIN.

(in-package #:pg)

(defconstant +query-sort-merge-fan-in+ 32)

(defun explain-heap-row-width (table)
  (/ (* 8192 (table-page-estimate table)) (max 1 (table-row-estimate table))))

(defun explain-sort-cost (input-cost rows output-rows table)
  "Estimate comparison CPU, temporary page transfers, and output CPU.
cost_tuplesort in optimizer/path/costsize.c supplies the comparison and
extraction model. Native work memory charges include record containers.
Heap bytes per row approximate the payload for a direct scan or
column-only projection. Estimate run counts from retained record bytes and
charge sequential I/O for the payload on each estimated merge pass."
  (let* ((tuples (max 2 rows))
         (memory (max 1 (effective-query-work-memory-bytes)))
         (heap-width (explain-heap-row-width table))
         (record-width (+ heap-width (query-spill-record-size #(0 #() #()))))
         (input-bytes (* rows record-width))
         (spills (>= (* output-rows record-width) memory))
         (bounded (and (< output-rows rows) (not spills)
                       (or (> tuples (* 2 output-rows)) (> input-bytes memory))))
         (comparison-width (if bounded (max 2 (* 2 output-rows)) tuples))
         (io-cost
           (if spills
               (let* ((runs (max 2 (ceiling input-bytes memory)))
                      (fan-in (min +query-sort-merge-fan-in+
                                   (max 2 (floor memory record-width))))
                      (passes (max 1 (ceiling (log runs fan-in)))))
                 (* 2 (ceiling (* rows heap-width) 8192) passes))
               0))
         (startup (+ input-cost (* 0.005d0 tuples (log comparison-width 2.0d0)) io-cost)))
    (values output-rows startup (+ startup (* 0.0025d0 output-rows)))))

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

(defun fractional-scan-cost (total startup fraction)
  (if fraction (+ startup (* fraction (- total startup))) total))

(defun gin-query-fits-work-memory-p (query)
  "Posting cursors retain up to one page per token. Check both the
planning setting and the setting at a later Bind."
  (<= (gin-query-workspace-bytes query) (effective-query-work-memory-bytes)))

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
