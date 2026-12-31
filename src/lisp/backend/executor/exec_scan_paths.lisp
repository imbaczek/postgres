;;;; exec_scan_paths.lisp -- Scan path construction, selectivity, and cost estimation.

(in-package #:pg)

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
