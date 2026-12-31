;;;; Project terminal columns and reopen bounded index probes under their leases.

(in-package #:pg)

(defun terminal-wire-column-slot (node)
  "Recognize a root projection whose wire consumer only needs one column."
  (when (eq (first node) :project)
    (let* ((targets (second node))
           (expression (getf (first targets) :expr)))
      (when (and (eq (first expression) :col)
                 (null (rest targets))
                 (null (project-set-projection-node node)))
        (1- (second expression))))))

(defun portal-wire-column-slot (node)
  "Recognize a single-column portal even under a plain LIMIT or OFFSET.
Keep point-rescan and packed FETCH admission restricted to direct projects.
WITH TIES needs the source environment to compare the boundary keys."
  (if (eq (first node) :limit)
      (let* ((project (third node))
             (slot (terminal-wire-column-slot project)))
        (and slot (not (eq (sixth node) :with-ties))
             (null (fourth project)) (base-scan-through-filters (third project))
             slot))
      (terminal-wire-column-slot node)))

(defvar *terminal-fetch-row* nil
  "Single-column output borrowed by a synchronous wire or FETCH receiver.")

(defun plan-input-below-filters (node)
  "Inspect the producer without changing which filters the iterator runs."
  (loop while (eq (first node) :filter) do (setf node (third node))
        finally (return node)))

(defun bind-slot-projection (targets &key retain-input-p destination scratch)
  "Project bare columns into DESTINATION or a fresh result vector. RETAIN-INPUT-P
requests the (values . environment) pair consumed by a general Project caller.
DESTINATION is borrowed until the next call. A bounded sort instead supplies
SCRATCH because its current destination changes when the heap admits a row."
  (let ((slots (map 'vector (lambda (target) (1- (second (getf target :expr)))) targets)))
    (lambda (row origins)
      (declare (ignore origins))
      (let ((result (or destination (car scratch) (make-array (length slots)))))
        (dotimes (i (length slots))
          (setf (svref result i) (aref row (svref slots i))))
        (values (if retain-input-p (cons result row) result) nil)))))

(defun index-range-enforces-integer-filter-p (qual child relations)
  "Recognize a filter fully enforced by the currently admitted index range.
Check after admission because a prepared index scan can fall back to a
sequential scan. Signed integer bounds preserve SQL ordering and exclude NULL.
Expression and partial indexes keep their heap filters. Return the admitted
path as a second value on success."
  (when (member (first child) '(:index-scan :index-only-scan))
    (let ((path (matching-physical-index-path child (physical-scan-relation child relations))))
      (when (and path (select-scan-path-range path)
                 (not (index-has-expressions-p (select-scan-path-index path)))
                 (null (physical-index-scan-parameter child))
                 (equal (fifth child) (select-scan-path-qual path)))
        (let ((bounds (where-conjuncts (select-scan-path-qual path))))
          (when (every (lambda (term)
                         (and (member term bounds :test #'equal)
                              (eq (first term) :binop)
                              (member (expr-type (third term)) '(:int2 :int4 :int8))
                              (member (expr-type (fourth term)) '(:int2 :int4 :int8))))
                       (where-conjuncts qual))
            (values t path)))))))

(defun restartable-ordered-index-scan (plan relations)
  "Return the exact physical node of a simple ordered integer range.
Recheck ordering on the admitted path, just as for ordered aggregates.
A point cursor, a runtime endpoint or any operation outside a direct
single-column projection, its enforced filter and plain LIMIT stays
on the existing lease path."
  (let* ((node (query-plan-physical plan))
         (prepared (query-plan-prepared plan))
         (order (getf prepared :order))
         (project (if (eq (first node) :limit)
                      (when (and (typep (second node) '(or null (integer 0)))
                                 (typep (fifth node) '(or null (integer 0)))
                                 (null (sixth node)))
                        (third node))
                      node))
         (filter (and (eq (first project) :project) (null (fourth project))
                      (third project)))
         (scan (and (eq (first filter) :filter) (third filter)))
         (path (and (eq (first scan) :index-scan) order (null (rest relations)) (portal-wire-column-slot node)
                    (notany (lambda (key) (getf prepared key)) '(:ctes :sublinks :set-functions :windows))
                    (nth-value 1 (index-range-enforces-integer-filter-p (second filter) scan relations)))))
    (when path
      (let* ((relation (first relations))
             (table (getf relation :table))
             (index (select-scan-path-index path))
             (range (select-scan-path-range path))
             (backward (select-index-range-backward-p range)))
        (when (and (null (getf relation :registered-toast-nodes))
                   (null (getf relation :row-source))
                   (null (select-index-range-runtime-terms range))
                   (select-index-range-ordered-p range)
                   (eq (eighth scan) (if backward :backward :forward))
                   (< (select-index-range-equality-count range) (length (pg-index-columns index)))
                   (every (lambda (type) (member type '(:int2 :int4 :int8))) (index-types index table)))
          (let* ((terms (where-conjuncts (select-scan-path-qual path)))
                 (comparisons (index-range-comparisons terms 0))
                 (proof (copy-path-for-index-order path)))
            (when (and (= (length terms) (length comparisons))
                       (notany #'sixth comparisons)
                       (some (lambda (term) (not (string= "=" (second term)))) comparisons)
                       (satisfy-index-order table proof order (getf prepared :targets) comparisons)
                       (eql backward (select-index-range-backward-p (select-scan-path-range proof))))
              scan)))))))

(defun exact-index-equality-layout (qual child relations)
  "Resolve the invariant part of a single-column equality proof.
The caller must check the actual value against the indexed width."
  (when (and (member (first child) '(:index-scan :index-only-scan)) (null (rest relations))
             (eq qual (fifth child)) (eq (first qual) :binop) (equal (second qual) "="))
    (let* ((relation (physical-scan-relation child relations))
           (path (matching-physical-index-path child relation))
           (index (and path (select-scan-path-index path))))
      (when (and index (btree-index-p index) (eq qual (select-scan-path-qual path))
                 (not (select-scan-path-range path))
                 (not (index-has-expressions-p index)) (not (pg-index-predicate index))
                 (null (rest (pg-index-columns index))))
        (multiple-value-bind (attnum operator value type parameter) (index-comparison-constant qual)
          (declare (ignore operator))
          (and attnum (eql attnum (first (pg-index-columns index)))
               (eq parameter (physical-index-scan-parameter child))
               (eq parameter (select-scan-path-parameter-expr path))
               (eq (sixth child) (select-scan-path-key path))
               (if parameter (eq (first parameter) :parameter) (sixth child))
               (values path parameter value type
                       (pg-column-type (aref (pg-class-columns (getf relation :table))
                                             (1- attnum))))))))))

(defun exact-index-equality-path (qual child relations)
  "Require a representable key before omitting the heap comparison."
  (multiple-value-bind (path parameter value type index-type)
      (exact-index-equality-layout qual child relations)
    (and path
         (index-key-value-fits-p
          (if parameter (query-parameter-slot (second parameter) *query-parameter-values*) value)
          type index-type)
         path)))

(defun read-terminal-index-tid (table layout slot block offnum)
  "Copy a single visible result before releasing the heap page and sending any output."
  (with-buf-read-page (page (pg-class-relfilenode table) block)
    (when page
      (with-live-page-item (page offnum offset length)
        (check-heap-item-bounds page offset length)
        (when (heap-page-item-visible-p page offset *current-snapshot*)
          (let ((row (decode-visible-index-row
                      page offset (+ offset length) (page-u16 page (+ offset +heap-tuple-infomask-off+))
                      table (pg-class-columns table) *current-snapshot*
                      (index-rescan-layout-reader layout) :only-slot slot)))
            (vector (svref row slot))))))))

(defun read-terminal-index-versions (table layout slot cursor tid first-block first-offset)
  "TID already holds the second physical match. Keep the first visible
result private until the cursor ends. Two visible rows require streaming
before the probe has sent any DataRow."
  (let ((result (read-terminal-index-tid table layout slot first-block first-offset)))
    (loop
      (check-for-interrupts)
      (let ((row (read-terminal-index-tid table layout slot (car tid) (cdr tid))))
        (when row
          (when result (return nil))
          (setf result row)))
      (unless (btree-cursor-next-tid cursor tid)
        (return (values result t))))))

(defun terminal-index-status-cache (node)
  "Reuse terminal FullXID statuses only for a current session branch and
the same CLOG stream. The ordinary page cache lasts one page visit and
cannot cover repeated point probes. A fresh snapshot still checks XIP,
command IDs and the visibility horizon before consulting these statuses."
  (let ((cache *session-index-branches*)
        (stream *clog-stream*))
    (when (and stream (btree-branch-cache-current-p cache node))
      (let ((entry (btree-branch-cache-terminal-status cache)))
        (unless (eq stream (car entry))
          (setf entry (cons stream (make-clog-terminal-status-cache))
                (btree-branch-cache-terminal-status cache) entry))
        (cdr entry)))))

(defun probe-terminal-index-row (table index layout slot value)
  "Use the normal leased index cursor without building a portal iterator.
Check multiple versions only after the second physical match."
  (let* ((node (pg-index-relfilenode index))
         (lease (borrow-select-index-lease node))
         (key (and lease (funcall (index-rescan-layout-key-reader layout) value))))
    (when key
      (let ((cursor (open-select-index-cursor-unlocked node key lease))
            (tid (cons nil nil)))
        (declare (dynamic-extent tid))
        (unless (btree-cursor-next-tid cursor tid)
          (return-from probe-terminal-index-row (values nil t)))
        (let ((block (car tid))
              (offnum (cdr tid))
              (*clog-terminal-status-cache*
                (or *clog-terminal-status-cache* (terminal-index-status-cache node))))
          (if (btree-cursor-next-tid cursor tid)
              (read-terminal-index-versions table layout slot cursor tid block offnum)
              (values (read-terminal-index-tid table layout slot block offnum) t)))))))

(defun bind-terminal-index-rescan (plan relations)
  "Bind invariant key and projection metadata for a prepared point lookup.
As in ExecReScanIndexScan, fetch the current parameter for every probe.
Require the same admitted path and column layout before using the reader."
  (let* ((root (query-plan-physical plan))
         (slot (terminal-wire-column-slot root))
         (filter (and (eq (first root) :project) (null (cdddr root))
                      (every (lambda (target) (eq (first (getf target :expr)) :col))
                             (second root))
                      (third root)))
         (scan (and (eq (first filter) :filter) (third filter))))
    (multiple-value-bind (path parameter value type index-type)
        (when (eq (first scan) :index-scan)
          (exact-index-equality-layout (second filter) scan relations))
      (declare (ignore value))
      (when (and path parameter)
        (let* ((relation (first relations))
               (table (getf relation :table))
               (columns (pg-class-columns table))
               (index (select-scan-path-index path))
               (singleton (and slot (pg-index-unique-p index)
                               (not (pg-column-dropped-p (aref columns slot)))))
               (number (second parameter))
               (types (list index-type)))
          (when (or (getf relation :join-order-base) (getf relation :row-source))
            (return-from bind-terminal-index-rescan nil))
          (let ((layout (make-index-rescan-layout
                         :key-reader (lambda (key) (encode-select-parameter-key key type types))
                         :reader (make-canonical-heap-row-reader columns nil)
                         :presence (vector (ensure-select-source-identity relation))
                         :placement (bind-slot-projection (second root) :retain-input-p (null slot)))))
            (lambda (registered current-slot &optional probe-p)
              (when (and *iterator-index-scan-domain-p* (eql current-slot slot)
                         (not *query-plan-instrumentation-p*) (not *datum-origin-capture*)
                         (not *query-sort-project*)
                         (not (wire-text-slots-for-scan scan))
                         (null (rest registered))
                         (eq (getf (first registered) :table) table)
                         (eq (pg-class-columns table) columns)
                         (eq (getf (first registered) :path) path))
                ;; Read the current portal's key for both direct and streaming probes.
                (let ((key (query-parameter-slot number *query-parameter-values*)))
                  (when (index-key-value-fits-p key type index-type)
                    (if probe-p
                        (when singleton (probe-terminal-index-row table index layout slot key))
                        (make-select-index-scan-iterator
                         table path *current-snapshot* (first registered) registered
                         key nil *select-toast-demand* nil :row-destination (when slot (make-array (length columns)))
                                                           :only-slot slot :rescan layout))))))))))))

(defun index-scan-residual-filter (qual child relations)
  "Return the filter remaining after exact index equalities are enforced.
Only descend through AND. Preserve the original tree for other portals and
keep clauses that the admitted path or current bound value cannot enforce."
  (cond ((not (member (first child) '(:index-scan :index-only-scan))) qual)
        ((eq (first qual) :and)
         (let ((left (index-scan-residual-filter (second qual) child relations))
               (right (index-scan-residual-filter (third qual) child relations)))
           (cond ((null left) right)
                 ((null right) left)
                 ((and (eq left (second qual)) (eq right (third qual))) qual)
                 (t (list* :and left right (cdddr qual))))))
        ((exact-index-equality-path qual child relations) nil)
        (t qual)))

(defun make-terminal-index-only-input (scan qual relations bind-layout)
  "Use a private row layout only when the admitted scan enforces the
entire filter. No other consumer may see unused or partial values."
  (when (and (eq (first scan) :index-only-scan)
             (not *query-plan-instrumentation-p*) (not *statement-statistics-store*)
             (not *datum-origin-capture*) (not *select-toast-slice-plan*) (null (rest relations))
             (or (not qual) (index-range-enforces-integer-filter-p qual scan relations)
                 (null (index-scan-residual-filter qual scan relations))))
    (let* ((relation (physical-scan-relation scan relations))
           (path (matching-physical-index-path scan relation))
           (table (getf relation :table))
           (layout (and path table (not (getf relation :partition-slots))
                        (funcall bind-layout (select-scan-path-index path) table))))
      (when layout
        (make-physical-index-iterator
         scan relations relation :return-layout layout
         :scratch (list (make-array (length (pg-class-columns table)))))))))

(defun make-included-column-input (child relations targets)
  "Skip decoding the comparison key for a bare projection of INCLUDE columns."
  (let ((filter (eq (first child) :filter)))
    (make-terminal-index-only-input
     (if filter (third child) child) (when filter (second child)) relations
     (lambda (index table)
       (when (every (lambda (target)
                      (member (second (getf target :expr)) (pg-index-include-columns index)))
                    targets)
         (index-return-layout index table :image-only-p t))))))
