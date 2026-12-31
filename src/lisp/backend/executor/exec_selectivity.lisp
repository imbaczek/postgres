;;;; Relation sizes and equality, histogram and filter selectivity estimates.

(in-package #:pg)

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

(defun planner-visible-fraction (table pages)
  "Scale the last VACUUM or ANALYZE count to today's heap extent.
Only execution may use the actual VM bit to authorize a return."
  (min 1.0d0 (/ (or (fourth (current-vacuum-page-estimate table)) 0) (float pages 1.0d0))))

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

(defun explain-column-groups (table column rows)
  "Count analyzed values including the NULL group, capped by the input."
  (let ((statistics (when table (table-statistics-column table column))))
    (when statistics
      (max 1 (min rows (+ (pg-column-statistics-distinct-count statistics)
                          (if (plusp (pg-column-statistics-null-fraction statistics)) 1 0)))))))
