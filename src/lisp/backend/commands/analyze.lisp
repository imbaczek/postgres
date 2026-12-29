;;;; analyze.lisp -- bounded table samples and planner statistics.

(in-package #:pg)

(defconstant +analyze-sample-size+ 300)
(defconstant +analyze-sample-memory-bytes+ (* 4 1024 1024))
(defconstant +analyze-mcv-count+ 10)
(defvar *analyze-random-function* #'random)

(defun analyze-array-memory-estimate (array element-bytes value-estimator
                                      &optional scan-elements-p)
  (multiple-value-bind (backing offset) (array-displacement array)
    (declare (ignore offset))
    (+ 64
       (if backing
           (funcall value-estimator backing)
           (* element-bytes (array-total-size array)))
       (if scan-elements-p
           (loop for index below (array-total-size array)
                 sum (funcall value-estimator
                              (row-major-aref array index)))
           0))))

(declaim (notinline sql-array-p sql-array-elements sql-array-dimensions sql-array-lower-bounds))

(declaim (ftype function compare-3way sql-group-value-payload))

(defun analyze-value-memory-estimate (value)
  (cond
    ((sql-array-p value)
     (+ 64 (analyze-value-memory-estimate (sql-array-elements value))
        (analyze-value-memory-estimate (sql-array-dimensions value))
        (analyze-value-memory-estimate (sql-array-lower-bounds value))))
    ((sql-jsonb-p value) (+ 32 (analyze-value-memory-estimate (sql-jsonb-value value))))
    ((stringp value)
     ;; Use total size, not LENGTH, so adjustable/fill-pointer strings are
     ;; charged for the storage retained by the sampled row.
     (analyze-array-memory-estimate value 4 #'analyze-value-memory-estimate))
    ((and (vectorp value)
          (typep value '(vector (unsigned-byte 8))))
     ;; BYTEA equality and storage both operate on octets.  Array displacement
     ;; and adjustable capacity matter because sampled rows are shallow copies.
     (analyze-array-memory-estimate value 1 #'analyze-value-memory-estimate))
    ((vectorp value)
     (analyze-array-memory-estimate value 8 #'analyze-value-memory-estimate t))
    ((consp value)
     (+ 48
        (analyze-value-memory-estimate (car value))
        (analyze-value-memory-estimate (cdr value))))
    ((sql-decimal-p value)
     (+ 32 (analyze-value-memory-estimate (sql-decimal-coefficient value))))
    ((integerp value)
     (if (typep value 'fixnum)
         0
         (+ 16 (ceiling (integer-length value) 8))))
    ((rationalp value)
     (+ 32
        (analyze-value-memory-estimate (numerator value))
        (analyze-value-memory-estimate (denominator value))))
    ((floatp value) 32)
    ((complexp value)
     (+ 32
        (analyze-value-memory-estimate (realpart value))
        (analyze-value-memory-estimate (imagpart value))))
    ((symbolp value)
     (if (symbol-package value)
         0
         (+ 32 (* 2 (length (symbol-name value))))))
    (t 64)))

(defun analyze-row-memory-estimate (row)
  "Estimate retained row bytes for the values the heap decoder can produce.

PostgreSQL's analyze.c:compute_distinct_stats accounts for variable-width
datums and avoids detoasting values wider than its statistics threshold.  This
Lisp path also limits the reservoir's retained shallow-copy payload to 4 MiB."
  (+ 24
     (* 8 (length row))
     (loop for value across row
           sum (analyze-value-memory-estimate value))))

(defun analyze-sample-capacity (maximum-row-bytes)
  (if (zerop maximum-row-bytes)
      +analyze-sample-size+
      (max 1 (min +analyze-sample-size+
                  (floor +analyze-sample-memory-bytes+ maximum-row-bytes)))))

(defun analyze-shrink-reservoir (sample capacity)
  "Uniformly reduce SAMPLE to CAPACITY, clearing discarded row references."
  (loop while (> (fill-pointer sample) capacity)
        for last = (1- (fill-pointer sample))
        for slot = (funcall *analyze-random-function* (fill-pointer sample))
        do (setf (aref sample slot) (aref sample last)
                 (aref sample last) nil)
           (decf (fill-pointer sample)))
  sample)

(declaim (inline analyze-next-selection))

(declaim (inline analyze-uniform analyze-next-candidate))

(defun analyze-uniform ()
  "Draw a midpoint strictly inside (0,1), even after taking a 300th root."
  (- 1d0 (* (+ 0.5d0 (the (unsigned-byte 42) (funcall *analyze-random-function* (ash 1 42))))
            (scale-float 1d0 -42))))

(defun analyze-next-candidate (seen weight)
  "Next visible ordinal whose independent uniform priority falls below WEIGHT."
  (declare (type double-float weight))
  (if (= weight 1d0)
      (1+ seen)
      (let* ((remaining (- 1d0 weight))
             ;; When subtraction rounds to one, log(1-p) rounds to -p.
             (denominator (if (= remaining 1d0) (- weight) (log remaining))))
        (+ seen 1 (floor (/ (log (analyze-uniform)) denominator))))))

(defun analyze-next-selection (seen weight)
  "Return the next selected visible ordinal and its updated weight.
Algorithm L maintains the largest of the retained uniform priorities
without storing them. After scaling WEIGHT by the maximum
of K independent uniform draws, each new priority falls below the
threshold with that probability, giving a geometric skip.
Unlike Algorithm R this needs no random draw for each rejected tuple."
  (declare (type double-float weight))
  (let ((threshold (the (double-float (0d0) (1d0))
                        (* weight (exp (/ (log (analyze-uniform)) +analyze-sample-size+))))))
    (values (analyze-next-candidate seen threshold) threshold)))

(declaim (inline analyze-add-reservoir-tuple))

(defun analyze-add-reservoir-tuple (page offset length ordinal sample &optional positions)
  "Retain an owned copy of a selected tuple and its physical ordinal.
Reservoir slots stay private until sampling ends, so a replacement of
the same width can overwrite its predecessor without retaining a page."
  (declare (type (simple-array (unsigned-byte 8) (*)) page)
           (type (unsigned-byte 15) offset length)
           (type (vector t) sample)
           (type (or null simple-vector) positions)
           (optimize (speed 3)))
  (let* ((append-p (< (fill-pointer sample) (array-dimension sample 0)))
         (slot (if append-p (fill-pointer sample)
                   (funcall *analyze-random-function* (length sample))))
         (old (the (or null (simple-array (unsigned-byte 8) (*)))
                   (unless append-p (aref sample slot))))
         (tuple (if (and old (= (length old) length))
                    (replace old page :start2 offset :end2 (+ offset length))
                    (subseq page offset (+ offset length)))))
    (if append-p (vector-push tuple sample)
        (setf (aref sample slot) tuple))
    (when positions (setf (aref positions slot) ordinal))
    (values sample slot)))

(defconstant +analyze-wide-value+ :analyze-wide-value
  "Marker for a non-NULL datum exceeding PostgreSQL's ANALYZE width cutoff.")

(defvar *autoanalyze-stop-requested-p* nil
  "Cooperative stop predicate for the maintenance worker's read-only sample.")

(defun check-analyze-interrupts (&optional (iteration 0))
  "Abandon an unpublished sample on shutdown. No vacuum edits need flushing."
  (check-for-interrupts)
  (when (and *autoanalyze-stop-requested-p* (zerop (mod iteration 64))
             (funcall *autoanalyze-stop-requested-p*))
    (throw 'stop-autoanalyze :stopped)))

(defun analyze-page-keys (table)
  "Select up to eight distinct leading B-tree columns with native signed order.
Keep the extra work bounded on tables with many or overlapping indexes."
  (let ((keys nil))
    (dolist (index (table-indexes table nil #'usable-plain-index-p) keys)
      (when (btree-index-p index)
        (let* ((slot (1- (first (pg-index-columns index))))
               (column (aref (pg-class-columns table) slot)))
          (when (and (not (assoc slot keys)) (not (pg-column-dropped-p column))
                     (member (pg-column-type column) '(:int2 :int4 :int8 :date :timestamp :timestamptz)))
            (push (list slot) keys)
            (when (= (length keys) 8) (return keys))))))))

(defun analyze-page-sample-blocks (nblocks)
  "Select one page per stratum. When the strata differ in width, rotate
them by a random offset so each page has the same chance of selection.
Return the chosen blocks in scan order."
  (let* ((count (min 128 (floor nblocks 16)))
         (shift (if (or (zerop count) (zerop (mod nblocks count)))
                    0
                    (funcall *analyze-random-function* nblocks))))
    (sort (loop for i below count
                for low = (floor (* nblocks i) count)
                for high = (floor (* nblocks (1+ i)) count)
                collect (mod (+ shift low (funcall *analyze-random-function* (- high low))) nblocks))
          #'<)))

(defun analyze-sample-index-page (page keys columns snapshot my-xid)
  "Summarize visible keys while the sampled page is pinned. Reuse BRIN's
signed min/max rules. Only the summaries survive the visit."
  (let ((last (reduce #'max keys :key #'car))
        (row (make-array (length columns)))
        (state (make-heap-page-visibility)))
    (declare (dynamic-extent state row))
    (dolist (key keys)
      (push (make-brin-summary) (cdr key)))
    (do-live-page-items (page offnum off len t)
      (check-heap-item-bounds page off len)
      (when (heap-page-item-visibility page off snapshot my-xid state)
        (deform-heap-tuple page columns :start off :limit (+ off len) :metadata :none
          :demand last :decode-through last :destination row)
        (dolist (key keys)
          (brin-add-value (second key) (svref row (car key))))))))

(defun analyze-page-extrema (summaries)
  "One-sided bounds need only the marginal minima and maxima. Include
empty and all-NULL pages in the denominator, but omit their bounds."
  (list (length summaries)
        (loop for summary in summaries when (brin-summary-minimum summary) collect it)
        (loop for summary in summaries when (brin-summary-maximum summary) collect it)))

(defun analyze-sample-visible-sources (sources snapshot &key track-sources-p)
  "Use one Algorithm L reservoir across physical heaps. SOURCE pairs name the
leaf descriptor and node, so inherited samples stay uniform across unequal
leaves while retaining just one origin per sampled tuple."
  (let* ((blocks (mapcar (lambda (source)
                           (list (car source) (cdr source) (buf-nblocks (cdr source))))
                         sources))
         (total-blocks (loop for (nil nil count) in blocks sum count))
         (page-keys (when (and (>= total-blocks 512) (null (rest blocks)) (not track-sources-p))
                      (analyze-page-keys (caar blocks))))
         (page-blocks (when page-keys (analyze-page-sample-blocks total-blocks)))
         (scratch (make-sequential-scan-page total-blocks))
         (*clog-terminal-status-cache* (make-clog-terminal-status-cache))
         (my-xid (and *backend* (backend-xid *backend*)))
         (estimate (loop for (table) in blocks sum (or (pg-class-reltuples table) 0)))
         (target (* 2 +analyze-sample-size+))
         (sample (make-array +analyze-sample-size+ :fill-pointer 0))
         (owners (when track-sources-p (make-array +analyze-sample-size+)))
         (positions
           (when (some (lambda (source)
                         (some (lambda (column)
                                 (and (not (pg-column-dropped-p column))
                                      (member (pg-column-type column)
                                              '(:int2 :int4 :int8 :uuid :date :timestamp :timestamptz))))
                               (pg-class-columns (car source))))
                       sources)
             (make-array +analyze-sample-size+))))
    (flet ((scan (weight)
             (declare (type double-float weight) (optimize (speed 3)))
             (setf (fill-pointer sample) 0)
             (let ((row-count 0)
                   (tuple-bytes 0)
                   (next (analyze-next-candidate 0 weight)))
               #+64-bit (declare (type fixnum row-count tuple-bytes))
               (dolist (source blocks)
                 (destructuring-bind (table node nblocks) source
                   (dotimes (block nblocks)
                     (check-analyze-interrupts block)
                     (with-buf-read-page (page node block :main scratch)
                       ;; A reservoir retry reuses the first scan's complete page sample.
                       (when (eql block (first page-blocks))
                         (pop page-blocks)
                         (when page
                           (analyze-sample-index-page page page-keys (pg-class-columns table) snapshot my-xid)))
                       (when page
                         (let ((state (make-heap-page-visibility)))
                           (declare (dynamic-extent state))
                           (do-live-page-items (page offnum off len t)
                             (check-heap-item-bounds page off len)
                             (when (heap-page-item-visibility page off snapshot my-xid state)
                               (incf row-count)
                               (incf tuple-bytes len)
                               (when (eql row-count next)
                                 (multiple-value-bind (retained slot)
                                     (analyze-add-reservoir-tuple
                                      page off len row-count sample positions)
                                   (declare (ignore retained))
                                   (when owners (setf (aref owners slot) table)))
                                 (if (< (length sample) +analyze-sample-size+)
                                     (setf next (analyze-next-candidate row-count weight))
                                     (multiple-value-setq (next weight)
                                       (analyze-next-selection row-count weight))))))))))))
               (values row-count tuple-bytes))))
      (multiple-value-bind (row-count tuple-bytes)
          (scan (if (> estimate target) (/ (float target 1d0) estimate) 1d0))
        (when (< (length sample) (min row-count +analyze-sample-size+))
          (multiple-value-setq (row-count tuple-bytes) (scan 1d0)))
        (values row-count sample tuple-bytes total-blocks
                (when positions
                  (let ((order (make-array (length sample))))
                    (dotimes (index (length sample))
                      (setf (svref order index) index))
                    (sort order (lambda (left right)
                                  (< (svref positions left) (svref positions right))))))
                owners page-keys)))))

(defun analyze-sample-visible-rows (table relfilenode snapshot)
  "Count and sample one heap through the shared physical-source reservoir."
  (analyze-sample-visible-sources (list (cons table relfilenode)) snapshot))

(defun analyze-estimate-distinct-count (row-count sample-count observed
                                        singleton-count doubleton-count)
  "Estimate distinct non-NULL values with a bounded Chao-style correction."
  (cond
    ((zerop sample-count) 0)
    ((<= row-count sample-count) observed)
    (t
     (let* ((unseen
              (if (plusp doubleton-count)
                  (ceiling (* singleton-count singleton-count)
                           (* 2 doubleton-count))
                  (floor (* singleton-count (max 0 (1- singleton-count))) 2)))
            (population (max 0 row-count)))
       (min population (+ observed unseen))))))

(defun analyze-byte-vector-p (value)
  (and (vectorp value)
       (typep value '(vector (unsigned-byte 8)))))

(defun analyze-byte-vector-content-hash (value &optional (start 0) (end (length value)))
  "Hash the selected octets identically in an owned value or a heap page.
Bucket equality still checks every octet."
  (declare (type (vector (unsigned-byte 8)) value)
           (type fixnum start end)
           (optimize (speed 3)))
  (flet ((hash-span (bytes)
           (loop with hash of-type (unsigned-byte 32) = #x811C9DC5
                 for i fixnum from start below end
                 do (setf hash (logand #xFFFFFFFF (* (logxor hash (aref bytes i)) #x01000193)))
                 finally (return (logand #xFFFFFFFF (logxor hash (- end start)))))))
    (declare (inline hash-span))
    ;; Specialize page and UUID reads while retaining displaced vectors.
    (if (typep value '(simple-array (unsigned-byte 8) (*)))
        (hash-span (the (simple-array (unsigned-byte 8) (*)) value))
        (hash-span value))))

(defun analyze-statistics-value-equal-p (left right)
  ;; PostgreSQL's analyze.c:compute_distinct_stats calls the column's equality
  ;; operator; bytea's byteaeq compares length and contents (bytea.c:814-844).
  ;; Keep EQUAL for other values so text remains case-sensitive.
  (cond ((and (sql-array-p left) (sql-array-p right))
         (zerop (compare-3way left right)))
        ((and (sql-jsonb-p left) (sql-jsonb-p right))
         (zerop (sql-jsonb-compare left right)))
        ((and (sql-uuid-p left) (sql-uuid-p right)) (zerop (sql-uuid-compare left right)))
        ((and (pg.sql-types::sql-inet-p left) (pg.sql-types::sql-inet-p right))
         (zerop (compare-sql-inet left right)))
        ((and (sql-timetz-p left) (sql-timetz-p right)) (zerop (sql-timetz-compare left right)))
        ((and (sql-interval-p left) (sql-interval-p right))
         (= (sql-interval-comparison-value left) (sql-interval-comparison-value right)))
        ((and (floatp left) (floatp right)) (zerop (sql-float-compare left right)))
        ((and (sql-numeric-p left) (sql-numeric-p right))
         (zerop (sql-numeric-compare left right)))
        ((and (analyze-byte-vector-p left) (analyze-byte-vector-p right))
         (equalp left right))
        (t (equal left right))))

(defun analyze-statistics-value-hash (value)
  (cond ((sql-array-p value) (sxhash (sql-group-value-payload value)))
        ((sql-jsonb-p value) (sxhash (sql-jsonb-equality-key value)))
        ((sql-uuid-p value) (analyze-byte-vector-content-hash (sql-uuid-bytes value)))
        ((pg.sql-types::sql-inet-p value)
         (multiple-value-bind (address prefix) (sql-inet-parts value)
           (logxor (analyze-byte-vector-content-hash address) (* #x01000193 prefix))))
        ((sql-timetz-p value) (sxhash (multiple-value-list (sql-timetz-comparison-values value))))
        ((sql-interval-p value) (sxhash (sql-interval-comparison-value value)))
        ((floatp value) (sxhash (sql-float-group-key value)))
        ((sql-numeric-special-p value) (sxhash value))
        ((sql-numeric-p value) (sxhash (sql-numeric-rational value)))
        ((analyze-byte-vector-p value) (analyze-byte-vector-content-hash value))
        (t (sxhash value))))

(defun analyze-finish-column-statistics (row-count sample-count null-count wide-count counts mcv)
  "Finish shared NULL and distinct estimates for logical or physical samples."
  (let* ((singletons (+ wide-count (count 1 counts :key #'cdr)))
         (doubletons (count 2 counts :key #'cdr))
         (nonnull (if (zerop sample-count) 0
                      (ceiling (* row-count (- sample-count null-count)) sample-count))))
    (make-pg-column-statistics
     :null-fraction (if (zerop sample-count) 0.0d0
                        (/ (float null-count 1.0d0) sample-count))
     :distinct-count (if (and (plusp wide-count) (null counts))
                         nonnull
                         (min nonnull (analyze-estimate-distinct-count
                                       row-count sample-count (+ wide-count (length counts))
                                       singletons doubletons)))
     :most-common-values mcv)))

(defun analyze-column-statistics (sample column-index row-count
                                  &key
                                    (value-hash
                                     #'analyze-statistics-value-hash))
  "Derive NULL, distinct, and top-10 MCV estimates from one column sample.

BYTEA-like vectors use content hashes and collision-checked buckets, matching
the type-specific equality semantics used by PostgreSQL's analyze.c.  Other
values retain the existing EQUAL behavior.  VALUE-HASH permits a forced
collision test without changing the production hash implementation."
  (let ((frequencies (make-hash-table :test #'equal))
        (values-in-order '())
        (null-count 0)
        (wide-count 0))
    (loop for row across sample
          for value = (aref row column-index)
          do (if (eq value +null+)
                 (incf null-count)
                 (if (eq value +analyze-wide-value+) (incf wide-count)
                     (let* ((key (funcall value-hash value))
                            (bucket (gethash key frequencies))
                            (entry (find value bucket
                                         :key #'car
                                         :test #'analyze-statistics-value-equal-p)))
                       (if entry
                           (incf (cdr entry))
                           (let ((new-entry (cons value 1)))
                             (push new-entry values-in-order)
                             (push new-entry (gethash key frequencies))))))))
    (let* ((sample-count (length sample))
           (counts (nreverse values-in-order))
           (mcv-counts
             (stable-sort
              (remove-if-not (lambda (entry) (> (cdr entry) 1))
                             (copy-list counts))
              #'> :key #'cdr))
           (mcv
             (loop for (value . count) in mcv-counts
                   for rank from 0 below +analyze-mcv-count+
                   collect (cons value (/ (float count 1.0d0)
                                          (max 1 sample-count))))))
      (analyze-finish-column-statistics row-count sample-count null-count wide-count counts mcv))))

(defun analyze-physical-column-value (table bytes index snapshot &optional scratch)
  "Fetch a sampled column using a reusable row vector. Like analyze.c's
std_fetch_func, stop at the requested field. Only a selected external
value needs the parent snapshot. Decoded values can outlive SCRATCH
because DEFORM-HEAP-TUPLE never reuses a datum without REUSE-SLOT."
  (let* ((columns (pg-class-columns table))
         (values (deform-heap-tuple bytes columns :demand index :decode-through index
                                                  :metadata :none :destination scratch
                                                  :max-varlena-size 1024 :wide-value +analyze-wide-value+)))
    (when (or (pg-column-dropped-p (aref columns index))
              (heap-external-varlena-p (aref values index)))
      (materialize-select-row table values snapshot nil :demand (list table (1+ index))))
    (aref values index)))

(defun analyze-scalar-histogram (entries value-at mcv-entries sample-count)
  "Build up to 33 finite equidepth bounds over non-MCV sample values."
  (declare (dynamic-extent value-at))
  (let ((count (- sample-count (reduce #'+ mcv-entries :key #'cdr :initial-value 0))))
    (when (> count 1)
      (let ((values (make-array count :fill-pointer 0)))
        (dolist (entry entries)
          (unless (member entry mcv-entries :test #'eq)
            (let ((scalar (planner-range-scalar (funcall value-at (car entry)))))
              (unless scalar (return-from analyze-scalar-histogram nil))
              (dotimes (copy (cdr entry))
                (vector-push scalar values)))))
        (sort values #'<)
        (let* ((last (1- (length values)))
               (buckets (min 32 last)))
          (loop for bucket from 0 to buckets
                collect (aref values (floor (* bucket last) buckets))))))))

(defun analyze-rank-mcv-candidates (entries value-at special-scalars-p)
  "Reserve slots within the MCV limit for up to three non-finite scalar values."
  (declare (dynamic-extent value-at))
  (let ((common nil) (special nil))
    (dolist (entry entries)
      (cond ((and special-scalars-p (planner-nonfinite-bound-side (funcall value-at (car entry))))
             (push entry special))
            ((> (cdr entry) 1) (push entry common))))
    (nconc (nreverse special) (stable-sort (nreverse common) #'> :key #'cdr))))

(defun analyze-key-correlation (sample physical-order type)
  "Measure the correlation of key sort rank with physical rank.
NULLs are excluded and equal keys keep physical order, as in analyze.c."
  (let ((ranks (make-array (length sample) :fill-pointer 0)))
    (loop for index across physical-order
          for value = (aref sample index)
          unless (eq value +null+)
            do (vector-push (cons value (length ranks)) ranks))
    (let ((count (length ranks)))
      (when (> count 1)
        (stable-sort ranks (if (eq type :uuid) (lambda (a b) (minusp (sql-uuid-compare a b))) #'<) :key #'car)
        (let* ((xy (loop for entry across ranks for rank from 0 sum (* rank (cdr entry))))
               (sum (/ (* (1- count) count) 2))
               (squares (/ (* (1- count) count (1- (* 2 count))) 6))
               (sum-squared (* sum sum)))
          (/ (float (- (* count xy) sum-squared) 1.0d0)
             (- (* count squares) sum-squared)))))))

(defun analyze-gin-token-counts (counts class value)
  "Count document frequencies, including structural false positives.
Use bounded hash buckets for costing only. A collision can bias the
planner toward a sequential scan but cannot remove a candidate."
  (dolist (token (gin-value-tokens class value))
    (let ((key (postgres-hash-octets token)))
      (when (or (< (hash-table-count counts) 4096) (gethash key counts))
        (incf (gethash key counts 0))))))

(defun analyze-frequent-tokens (counts sample-size remaining)
  "Keep repeated tokens under the sample's shared distribution budget."
  (let ((pairs
          (loop for key being the hash-keys of counts using (hash-value count)
                when (> count 1)
                  collect (cons key (min 1.0d0 (/ (float count 1.0d0) sample-size))))))
    (loop for pair in (stable-sort pairs #'> :key #'cdr)
          repeat (* 4 +analyze-mcv-count+)
          while (>= (car remaining) 48)
          do (decf (car remaining) 48)
          collect pair)))

(defun analyze-physical-column-statistics (table sample index row-count snapshot remaining
                                           &key physical-order (value-hash #'analyze-statistics-value-hash)
                                             (buckets (make-hash-table :test #'eql :size (length sample)))
                                             value-fn scratch-size)
  "Count values using physical tuple references for representatives.
REMAINING limits decoded distribution values retained across all columns."
  (let* ((type (pg-column-type (aref (pg-class-columns table) index)))
         (scratch (make-array (or scratch-size (length (pg-class-columns table)))))
         (fetch-value (or value-fn
                          (lambda (item scratch)
                            (analyze-physical-column-value table item index snapshot scratch))))
         (entries nil) (null-count 0) (wide-count 0)
         (scalar-p (planner-scalar-range-type-p type))
         (token-class (cond ((eq type :jsonb) +gin-jsonb-opclass+)
                            ((and (member type '(:text :varchar))
                                  (some (lambda (item)
                                          (and (trigram-index-p item) (eql (first (pg-index-columns item)) (1+ index))))
                                        (table-indexes table)))
                             +gin-trigram-opclass+)))
         (tokens (when token-class (make-hash-table)))
         ;; Plain strings and byte vectors are bounded by the raw datum
         ;; cutoff. Reuse them for equality rechecks and MCVs. Decoded
         ;; arrays can be much larger, so keep just their row indexes.
         (key-sample (when (or scalar-p (member type '(:text :varchar :bytea)))
                       (make-array (length sample)))))
    (flet ((value-at (row-index)
             (if key-sample (aref key-sample row-index)
                 (funcall fetch-value (aref sample row-index) scratch))))
      (loop for bytes across sample for row-index from 0
            for value = (funcall fetch-value bytes scratch)
            do (check-analyze-interrupts row-index)
               (when key-sample (setf (aref key-sample row-index) value))
               (cond ((eq value +null+) (incf null-count))
                     ((eq value +analyze-wide-value+) (incf wide-count))
                     (t (let* ((key (funcall value-hash value))
                               (entry (find-if
                                       (lambda (candidate)
                                         (analyze-statistics-value-equal-p
                                          value (value-at (car candidate))))
                                       (gethash key buckets))))
                          (when tokens (analyze-gin-token-counts tokens token-class value))
                          (if entry (incf (cdr entry))
                              (let ((new (cons row-index 1)))
                                (push new entries)
                                (push new (gethash key buckets))))))))
      (let* ((count (length sample))
             (ordered (nreverse entries))
             (ranked (analyze-rank-mcv-candidates
                      ordered #'value-at (member type '(:float4 :float8 :numeric))))
             (mcv nil)
             (mcv-entries nil))
        (loop for entry in ranked for rank from 0 below +analyze-mcv-count+
              for (row-index . frequency) = entry
              for value = (value-at row-index)
              for size = (analyze-value-memory-estimate value)
              when (<= size (car remaining))
                do (decf (car remaining) size)
                   (when scalar-p (push entry mcv-entries))
                   (push (cons value (/ (float frequency 1.0d0) (max 1 count))) mcv))
        (setf mcv (nreverse mcv))
        (let ((statistics (analyze-finish-column-statistics row-count count null-count wide-count ordered mcv)))
          (when tokens
            (setf (pg-column-statistics-gin-token-frequencies statistics)
                  (analyze-frequent-tokens tokens count remaining)))
          (when (and scalar-p (zerop wide-count))
            (let* ((bounds (analyze-scalar-histogram ordered #'value-at mcv-entries (- count null-count)))
                   (size (analyze-value-memory-estimate bounds)))
              (when (<= size (car remaining))
                (decf (car remaining) size)
                (setf (pg-column-statistics-histogram-bounds statistics) bounds))))
          (when (and physical-order (member type '(:int2 :int4 :int8 :uuid :date :timestamp :timestamptz)))
            (setf (pg-column-statistics-correlation statistics)
                  (analyze-key-correlation key-sample physical-order type)))
          statistics)))))

(defun analyze-partition-sample (children snapshot)
  "Use the shared reservoir once for all attached physical leaves."
  (multiple-value-bind (rows sample tuple-bytes blocks order owners)
      (analyze-sample-visible-sources
       (mapcar (lambda (child) (cons child (pg-class-relfilenode child))) children)
       snapshot :track-sources-p t)
    (declare (ignore blocks))
    (values rows tuple-bytes (map 'vector #'cons owners sample) order)))

(defun analyze-partition-sample-column (item index snapshot scratch)
  "Read one inherited column through its leaf descriptor and physical slot."
  (let* ((child (car item))
         (slots (partition-leaf-slots child))
         (slot (if slots (svref slots index) index)))
    (if slot
        (analyze-physical-column-value child (cdr item) slot snapshot scratch)
        +null+)))

(defun analyze-partition-sample-column-null-p (item index)
  "Check one inherited column's physical null bitmap without decoding JSON."
  (let* ((child (car item))
         (slots (partition-leaf-slots child))
         (slot (if slots (svref slots index) index)))
    (or (null slot)
        (analyze-physical-column-null-p child (cdr item) slot))))

(defun analyze-partitioned-table-statistics (parent children snapshot)
  "Derive inherited statistics from one uniform leaf reservoir, decoding one column at a time."
  (multiple-value-bind (row-count tuple-bytes selected physical-order)
      (analyze-partition-sample children snapshot)
    (make-pg-table-statistics
     :row-count row-count :sample-count (length selected)
     :average-tuple-bytes (when (plusp row-count) (ceiling tuple-bytes row-count))
     :columns
     (analyze-columns-statistics
      parent selected row-count snapshot physical-order
      #'analyze-partition-sample-column-null-p
      :scratch-size (or (loop for child in children
                              maximize (length (pg-class-columns child)))
                        (length (pg-class-columns parent)))
      :value-fn (lambda (item index snapshot scratch)
                  (analyze-partition-sample-column item index snapshot scratch))))))

(defun analyze-physical-column-null-p (table bytes index)
  "Check the tuple null bitmap or an absent column's catalog missing value."
  (if (>= index (page-u16 bytes +heap-tuple-natts-off+))
      (eq (pg-column-missing-value (aref (pg-class-columns table) index)) +null+)
      (and (logtest (page-u16 bytes +heap-tuple-infomask-off+) +heap-hasnull+)
           (logbitp (mod index 8)
                    (aref bytes (+ +size-of-heap-tuple-header+ (floor index 8)))))))

(defun analyze-columns-statistics (table sample row-count snapshot physical-order null-p
                                   &key value-fn scratch-size page-keys)
  "Apply one dropped/JSON/physical-column policy to heap and inherited samples.
Both paths share the distribution memory budget and reuse the per-column
frequency hash; only tuple decoding differs."
  (let* ((columns (pg-class-columns table))
         (statistics (make-array (length columns)))
         (buckets (make-hash-table :test #'eql :size (length sample)))
         (remaining (list +analyze-sample-memory-bytes+)))
    (loop for column across columns for index from 0
          do (check-analyze-interrupts index)
             (setf (aref statistics index)
                   (cond
                     ((pg-column-dropped-p column)
                      (make-pg-column-statistics :null-fraction 1.0d0 :distinct-count 0))
                     ((member (pg-column-type column) '(:json :json-array))
                      (let ((null-count
                              (count-if (lambda (item)
                                          (funcall null-p item index))
                                        sample)))
                        (make-pg-column-statistics
                         :null-fraction (if (zerop (length sample)) 0.0d0
                                            (/ (float null-count 1.0d0) (length sample)))
                         :distinct-count 0 :most-common-values nil)))
                     (t
                      (analyze-physical-column-statistics
                       table sample index row-count snapshot remaining
                       :physical-order physical-order
                       :buckets (clrhash buckets) :scratch-size scratch-size
                       :value-fn (when value-fn
                                   (lambda (item scratch)
                                     (funcall value-fn item index snapshot scratch))))))))
    (loop for (slot . summaries) in page-keys
          when summaries
            do (let* ((extrema (analyze-page-extrema summaries))
                      (bytes (analyze-value-memory-estimate extrema)))
                 (when (<= bytes (car remaining))
                   (decf (car remaining) bytes)
                   (setf (pg-column-statistics-page-extrema (svref statistics slot)) extrema))))
    statistics))

(defun analyze-table-statistics (table relfilenode snapshot)
  "Sample owned physical tuples and derive each column independently."
  (multiple-value-bind (row-count sample tuple-bytes nblocks physical-order owners page-keys)
      (analyze-sample-visible-rows table relfilenode snapshot)
    (declare (ignore owners))
    (values
     (make-pg-table-statistics
      :row-count row-count :sample-count (length sample)
      :average-tuple-bytes (when (plusp row-count) (ceiling tuple-bytes row-count))
      :columns (analyze-columns-statistics
                table sample row-count snapshot physical-order
                (lambda (item index)
                  (analyze-physical-column-null-p table item index))
                :page-keys page-keys))
     nblocks)))
