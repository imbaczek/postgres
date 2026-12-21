;;;; Serial hash join over the executor's resumable row iterators.

(in-package #:pg)

(defun hash-join-key-type-p (type)
  "Whether SQL equality on TYPE has a corresponding value hash."
  (member type '(:int2 :int4 :int8 :oid :float4 :float8 :interval
                 :date :time :timestamp :timestamptz :text :varchar :numeric :inet :uuid)))

(defun common-hash-join-key-type (left right)
  "Select a hash and equality implementation without converting the input values.
Signed integers of every width use Lisp integers, and TEXT and VARCHAR both
use strings. Equal values within each family therefore share an SXHASH."
  (cond ((eq left right) (and (hash-join-key-type-p left) left))
        ((and (member left '(:int2 :int4 :int8))
              (member right '(:int2 :int4 :int8))) :int8)
        ((and (member left '(:text :varchar))
              (member right '(:text :varchar))) :text)))

(defun combine-join-hash (hash value-hash)
  (logand #x3fffffff (logxor (* hash 33) value-hash)))

(declaim (inline hash-input-value))
(defun hash-input-value (row key)
  (if (integerp key) (aref row key) (funcall key row)))

(defun hash-join-row-hash (row slots types)
  "Hash the indexed components without allocating an intermediate key."
  (let ((hash 0))
    (loop for slot across slots
          for type across types
          for value = (hash-input-value row slot)
          do (when (eq value +null+) (return-from hash-join-row-hash nil))
             (let ((value-hash (case type
                                 ((:numeric :float4 :float8 :interval :inet :uuid)
                                  (analyze-statistics-value-hash value))
                                 (otherwise (sxhash value)))))
               (setf hash (combine-join-hash hash value-hash))))
    hash))

(declaim (inline hash-join-key-equal-p))

(defun hash-join-key-equal-p (lhs rhs type)
  "Recheck a hash collision with the admitted type's SQL equality."
  (and (not (eq lhs +null+)) (not (eq rhs +null+))
       (case type
         ((:text :varchar) (string= lhs rhs))
         (:numeric (zerop (sql-numeric-compare lhs rhs)))
         (:inet (zerop (compare-sql-inet lhs rhs)))
         (:uuid (zerop (sql-uuid-compare lhs rhs)))
         ((:float4 :float8) (zerop (sql-float-compare lhs rhs)))
         (:interval (= (sql-interval-comparison-value lhs)
                       (sql-interval-comparison-value rhs)))
         (otherwise (= lhs rhs)))))

(defun hash-join-keys-equal-p (left right left-slots right-slots types)
  (loop for left-slot across left-slots
        for right-slot across right-slots
        for type across types
        always (hash-join-key-equal-p (hash-input-value left left-slot) (hash-input-value right right-slot) type)))

(defun bind-joined-column-equality (qual)
  "Bind an ON test over a single joined row using the same NULL and
type rules as a hash collision recheck. The integer predicate binder
cannot certify borrowed strings or UUIDs. Require bare columns because
planner-visible identity calls still need ordinary expression evaluation."
  (multiple-value-bind (left right equality-p) (equality-column-references qual)
    (when (and equality-p (eq left (third qual)) (eq right (fourth qual))
               (eq (expr-type qual) :bool))
      (let ((type (common-hash-join-key-type (expr-type left) (expr-type right)))
            (a (1- (second left))) (b (1- (second right))))
        (when type
          (lambda (row)
            (hash-join-key-equal-p (aref row a) (aref row b) type)))))))

(defun bind-hash-join-key-test (left-slots right-slots types)
  "Resolve a single key once instead of walking three vectors per candidate."
  (unless (and (= (length left-slots) (length right-slots) (length types))
               (plusp (length types)) (every #'hash-join-key-type-p types))
    (error "invalid hash join key definition"))
  (if (= (length types) 1)
      (let ((a (aref left-slots 0)) (b (aref right-slots 0)) (type (aref types 0)))
        (lambda (left right)
          (hash-join-key-equal-p (hash-input-value left a) (hash-input-value right b) type)))
      (lambda (left right)
        (hash-join-keys-equal-p left right left-slots right-slots types))))

(defstruct hash-join-row
  values origins presence matched-p)

(defconstant +hash-join-batch-count+ 8)

(defconstant +hash-join-max-partition-bits+ 18
  "Bound depth-first repartitioning by the number of selected hash bits.")

(defun hash-join-row-charge (row origins presence)
  (+ +hash-join-entry-overhead-bytes+ (query-spill-record-size row) (* 8 (+ (length origins) (length presence)))))

(defun retain-hash-join-row (row origins presence &optional owned-p)
  (make-hash-join-row :values (if owned-p row (copy-seq row))
                      :origins (if owned-p origins (copy-seq origins))
                      :presence (if owned-p presence (copy-seq presence))))

(defstruct hash-join-partition
  (store (make-query-replay-store nil 0 t))
  (charge 0)
  first-hash
  (varying-bits 0))

(defstruct hash-join-batch
  build probe used-bits)

(defun hash-join-partition-index (hash bits)
  "Pack the selected hash bits, in low-to-high order, into a partition index."
  (let ((index 0))
    (loop for position from 0 while (plusp bits)
          for bit = (logand bits (- bits))
          do (unless (zerop (logand hash bit)) (setf index (logior index (ash 1 position))))
             (setf bits (logxor bits bit)))
    index))

(defun append-hash-join-partition (partitions index hash row origins presence build-p)
  (let ((partition (or (aref partitions index)
                       (setf (aref partitions index) (make-hash-join-partition)))))
    (when build-p
      (incf (hash-join-partition-charge partition) (hash-join-row-charge row origins presence))
      (when hash
        (let ((first-hash (hash-join-partition-first-hash partition)))
          (if first-hash
              (setf (hash-join-partition-varying-bits partition)
                    (logior (hash-join-partition-varying-bits partition) (logxor first-hash hash)))
              (setf (hash-join-partition-first-hash partition) hash)))))
    (append-query-replay-row (hash-join-partition-store partition) row origins presence)))

(defconstant +hash-join-spill-filter-bits+ 8192)

(defconstant +hash-join-spill-filter-bytes+
  (+ (/ +hash-join-spill-filter-bits+ 8) 32)
  "Reserve the bit vector payload and space for its header and alignment.")

(defconstant +hash-join-writer-charge+ (+ +hash-spill-stream-charge+ 96)
  "Include the cached quota writer owned by each partition output.")

(defconstant +hash-join-max-initial-batches+ 32
  "Bound simultaneously open writers on the first partition pass.")

(defconstant +hash-join-writer-reserve+ (* +hash-join-batch-count+ +hash-join-writer-charge+))

(defun hash-join-charge-buffers-p (memory-limit)
  ;; Tiny internal test budgets still exercise the requested row cap.
  (>= memory-limit (* 2 +hash-join-writer-reserve+)))

(defun hash-join-spill-filter-p (memory-limit preserve-probe-p)
  (and (not preserve-probe-p) (>= memory-limit 16384)))

(defun hash-join-initial-build-memory (memory-limit preserve-probe-p)
  "Reserve space for writers that can coexist with the initial table."
  (- memory-limit
     (if (hash-join-spill-filter-p memory-limit preserve-probe-p) +hash-join-spill-filter-bytes+ 0)
     (if (hash-join-charge-buffers-p memory-limit) +hash-join-writer-reserve+ 0)))

(defun hash-join-replay-build-memory (memory-limit match-map-limit)
  (- memory-limit (or match-map-limit 0)
     (if (hash-join-charge-buffers-p memory-limit)
         (* (if match-map-limit 3 2) +hash-spill-stream-charge+)
         0)))

(defun hash-join-initial-batch-count (memory-limit estimated-build-bytes replay-limit filter-p)
  "Size the first spill pass from the build estimate and its replay capacity."
  (let ((max-writers (min +hash-join-max-initial-batches+
                          (floor (- memory-limit (if filter-p +hash-join-spill-filter-bytes+ 0))
                                 (* 2 +hash-join-writer-charge+)))))
    ;; Reserve at most half the space left after the spill filter for
    ;; writers. Small internal budgets retain the default fanout.
    (if (and estimated-build-bytes (> max-writers +hash-join-batch-count+))
        (let ((batches (ceiling estimated-build-bytes replay-limit)))
          (min (ash 1 (1- (integer-length max-writers)))
               (ash 1 (integer-length (1- (max +hash-join-batch-count+ batches))))))
        +hash-join-batch-count+)))

(defun hash-join-spill-filter-index (hash)
  (logand (1- +hash-join-spill-filter-bits+) (logxor hash (ash hash -13) (ash hash -26))))

(defun record-hash-join-spill-hash (filter hash)
  (when (and filter hash)
    (setf (sbit filter (hash-join-spill-filter-index hash)) 1))
  hash)

(defun seal-hash-join-partitions (partitions)
  (loop for partition across partitions
        when partition
          do (let ((store (hash-join-partition-store partition)))
               (query-row-spool-seal (query-replay-store-spool store))
               (setf (query-replay-store-eof-p store) t))))

(defun partition-hash-join-input (input partitions slots types route build-p)
  "Consume and seal one side of a partition pass. ROUTE returns NIL to discard a row."
  (loop
    (multiple-value-bind (row present origins toast presence) (sql-iterator-next input)
      (declare (ignore toast))
      (unless present (return))
      (let* ((hash (hash-join-row-hash row slots types))
             (index (funcall route hash)))
        (when index
          (append-hash-join-partition partitions index hash row origins presence build-p)))))
  (close-sql-iterator input)
  (seal-hash-join-partitions partitions))

(defun close-hash-join-partition (partition)
  (when partition (close-query-replay-store (hash-join-partition-store partition))))

(defun release-hash-join-partitions (partitions &optional (index 0))
  (when (< index (length partitions))
    (unwind-protect (close-hash-join-partition (aref partitions index))
      (release-hash-join-partitions partitions (1+ index)))))

(defun close-hash-join-batch (batch)
  (unwind-protect (close-hash-join-partition (hash-join-batch-build batch))
    (close-hash-join-partition (hash-join-batch-probe batch))))

(defun close-hash-join-batches (batches)
  (when batches
    (unwind-protect (close-hash-join-batch (first batches))
      (close-hash-join-batches (rest batches)))))

(defun collect-hash-join-batches (used-bits writer adopt &optional (batch-count +hash-join-batch-count+))
  "Keep partition stores covered by cleanup until ADOPT takes ownership."
  (let ((build (make-array batch-count :initial-element nil))
        (probe (make-array batch-count :initial-element nil))
        (completed-p nil))
    (sb-sys:without-interrupts
      (unwind-protect
           (progn
             (sb-sys:with-local-interrupts (funcall writer build probe))
             (funcall adopt
                      (loop for lhs across build for rhs across probe
                            when (or lhs rhs)
                              collect (make-hash-join-batch :build lhs :probe rhs :used-bits used-bits)))
             (setf completed-p t))
        (unless completed-p
          (unwind-protect (release-hash-join-partitions build)
            (release-hash-join-partitions probe)))))))

(defun emit-hash-join-row (left left-origins left-presence entry residual build-left-p presence-cache output-row consume-pair)
  (let ((right (hash-join-row-values entry))
        (right-origins (hash-join-row-origins entry))
        (right-presence (hash-join-row-presence entry)))
    (when build-left-p
      (rotatef left right)
      (rotatef left-origins right-origins)
      (rotatef left-presence right-presence))
    (when (eq output-row :count-only)
      ;; Null extension passes NIL for the residual, as in ExecHashJoinImpl.
      (return-from emit-hash-join-row
        (when (or (null residual) (funcall residual left right)) (values 1 t))))
    (when consume-pair
      (funcall consume-pair left right)
      (return-from emit-hash-join-row (values nil t)))
    (let* ((row (if output-row (combine-select-join-environment left right nil output-row)
                    (concatenate 'simple-vector left right)))
           (origins (when *datum-origin-capture*
                      (let ((result (make-array (length row) :initial-element nil)))
                        (when left-origins (replace result left-origins))
                        (when right-origins (replace result right-origins :start1 (length left)))
                        result)))
           (presence (cached-query-row-presence left-presence right-presence presence-cache))
           (*query-row-origins* origins)
           (*query-row-presence* presence))
      (when (or (null residual) (eq t (funcall residual row)))
        (values row t origins nil presence)))))

;; Like nodeHash.c, keep bucket links separate from the tuple payload.
;; Index zero terminates a chain. A single scratch entry exposes each retained
;; scan row to the normal key recheck, residual and null-extension machinery.
(defstruct (compact-hash-build
            (:constructor make-compact-hash-build (rows heads links hashes matched charge)))
  (rows #() :type simple-vector)
  (heads nil :type (simple-array (unsigned-byte 32) (*)))
  (links nil :type (simple-array (unsigned-byte 32) (*)))
  (hashes nil :type (simple-array (unsigned-byte 32) (*)))
  (matched #* :type simple-bit-vector)
  (count 0 :type fixnum)
  (charge 0 :type fixnum)
  (scalar (vector nil) :type simple-vector)
  (entry (make-hash-join-row)))

(defconstant +compact-null-hash+ #xffffffff
  "Mark a preserved NULL key outside the 30-bit domain of HASH-JOIN-ROW-HASH.")

(defun compact-hash-layout (limit estimated-rows)
  "Estimate capacity from a two-field vector (32 bytes), a pointer, two
32-bit words and a rounded-up match bit. Charge heads and actual row sizes
against LIMIT separately. Reserve 512 bytes for headers and scan metadata."
  (let* ((capacity (min (ash 1 (integer-length (1- estimated-rows)))
                        (1- +compact-null-hash+) (floor (- limit 512) (+ 32 8 4 4 1))))
         (size (1+ capacity))
         (buckets (ash 1 (1- (integer-length capacity)))))
    (values size buckets (+ 512 (* 4 buckets) (* 16 size) (ceiling size 8)))))

(defun bounded-hash-build (limit estimated-rows)
  (multiple-value-bind (size buckets charge) (compact-hash-layout limit estimated-rows)
    (flet ((words (n) (make-array n :element-type '(unsigned-byte 32) :initial-element 0)))
      (make-compact-hash-build
       (make-array size :initial-element nil) (words buckets) (words size) (words size)
       (make-array size :element-type 'bit :initial-element 0)
       charge))))

(defun compact-hash-row (row prior)
  "Copy a borrowed row, sharing immutable duplicate fields with its bucket head.
Charge actual flat object sizes here. The generic spill estimate includes
overhead even for unboxed integers stored directly in the row vector."
  (let ((copy (copy-seq row))
        (bytes 0)
        (same (not (null prior))))
    (dotimes (i (length copy))
      (let ((value (svref copy i)))
        (cond ((and prior (or (integerp value) (typep value 'simple-string))
                    (equal value (svref prior i)))
               (setf (svref copy i) (svref prior i)))
              ((or (typep value 'fixnum) (symbolp value)))
              ((or (integerp value) (typep value 'simple-string))
               (incf bytes (sb-ext:primitive-object-size value)))
              (t (incf bytes (query-spill-value-size value))))
        (when (and same (not (eq (svref copy i) (svref prior i))))
          (setf same nil))))
    (if same (values prior 0)
        (values copy (+ bytes (sb-ext:primitive-object-size copy))))))

(defun compact-hash-payload (table row previous)
  "Store a lone scalar directly. UUID octets are owned by the scan datum,
so the table can keep them without retaining the wrapper or row vector.
Reconstruct both at the boundary where normal join processing needs them."
  (let* ((rows (compact-hash-build-rows table))
         (prior (svref rows previous))
         (value (and (= (length row) 1) (svref row 0))))
    (cond ((or (eq value +null+) (typep value 'fixnum)) (values value 0))
          ((integerp value) (values value (sb-ext:primitive-object-size value)))
          ((sql-uuid-p value)
           (let ((bytes (sql-uuid-bytes value)))
             (values bytes (sb-ext:primitive-object-size bytes))))
          (t (compact-hash-row row (and (simple-vector-p prior) (= (length prior) (length row)) prior))))))

(defun compact-hash-values (table index)
  "Expose a retained row until the next bucket step or partition write."
  (let ((datum (svref (compact-hash-build-rows table) index))
        (row (compact-hash-build-scalar table)))
    (if (simple-vector-p datum) datum
        (progn
          (setf (svref row 0) (if (typep datum '(simple-array (unsigned-byte 8) (16)))
                                  (%make-sql-uuid datum) datum))
          row))))

(defun compact-hash-insert (table hash row origins presence limit)
  (let* ((index (1+ (compact-hash-build-count table)))
         (rows (compact-hash-build-rows table))
         (heads (compact-hash-build-heads table))
         (bucket (logand (or hash 0) (1- (length heads))))
         (previous (aref heads bucket))
         (entry (compact-hash-build-entry table)))
    (when (or origins (not (simple-vector-p row)) (>= index (length rows)) (> (length presence) 1)
              (and (> index 1) (not (eq presence (hash-join-row-presence entry)))))
      (return-from compact-hash-insert nil))
    (multiple-value-bind (copy bytes)
        (compact-hash-payload table row previous)
      (when (<= (+ (compact-hash-build-charge table) bytes) limit)
        (setf (hash-join-row-presence entry) presence
              (svref rows index) copy
              (aref (compact-hash-build-links table) index) previous
              (aref (compact-hash-build-hashes table) index) (or hash +compact-null-hash+)
              (aref heads bucket) index
              (compact-hash-build-count table) index)
        (incf (compact-hash-build-charge table) bytes)))))

(defun compact-hash-chain (table hash &optional after)
  (let ((heads (compact-hash-build-heads table))
        (links (compact-hash-build-links table))
        (hashes (compact-hash-build-hashes table)))
    (loop for index = (if after (aref links after)
                          (aref heads (logand hash (1- (length heads)))))
            then (aref links index)
          until (zerop index)
          when (= hash (aref hashes index)) return index)))

(defun consume-compact-hash-chain (table first probe key-test build-left-p preserve-build-p consume)
  "Drain one resident bucket for a pure equijoin aggregate. Unlike a
row-producing join, this needs no resumable entry between matches.
As in ExecScanHashBucket, equal hashes still require key comparison."
  (let ((hash (aref (compact-hash-build-hashes table) first))
        (matched nil))
    (loop for index = first then (compact-hash-chain table hash index)
          while index
          do (check-for-interrupts)
             (let ((build (compact-hash-values table index)))
               (when (funcall key-test probe build)
                 (if build-left-p
                     (funcall consume build probe)
                     (funcall consume probe build))
                 (when preserve-build-p
                   (setf (sbit (compact-hash-build-matched table) index) 1))
                 (setf matched t))))
    matched))

(defun compact-hash-entry (table index)
  (let ((entry (compact-hash-build-entry table)))
    (setf (hash-join-row-values entry) (compact-hash-values table index)
          (hash-join-row-matched-p entry) (= 1 (sbit (compact-hash-build-matched table) index)))
    entry))

(defun spill-compact-hash-build (table partitions filter)
  "Only the default fanout reserves all writers alongside a live table."
  (loop for index from (compact-hash-build-count table) downto 1
        for word = (aref (compact-hash-build-hashes table) index)
        for hash = (unless (= word +compact-null-hash+) word)
        do (check-for-interrupts)
           (record-hash-join-spill-hash filter hash)
           (append-hash-join-partition partitions (logand (or hash 0) (1- (length partitions)))
                                       hash (prog1 (compact-hash-values table index)
                                              (setf (svref (compact-hash-build-rows table) index) nil))
                                       nil (hash-join-row-presence (compact-hash-build-entry table)) t)))

(defun spill-hash-join-build-table (buckets partitions filter)
  (maphash (lambda (hash entries)
             (record-hash-join-spill-hash filter hash)
             (let ((index (logand (or hash 0) (1- (length partitions)))))
               (dolist (entry entries)
                 (check-for-interrupts)
                 (append-hash-join-partition partitions index hash (hash-join-row-values entry)
                                             (hash-join-row-origins entry) (hash-join-row-presence entry) t))))
           buckets))

(defun drain-hash-join-build-table (buckets partitions slots types filter)
  "Release the initial table by largest partition charge before opening more writers."
  (let* ((count (length partitions))
         (groups (make-array count :initial-element nil))
         (charges (make-array count :initial-element 0)))
    ;; Move the existing bucket-list cells so releasing a group also releases
    ;; all its retained rows. Recompute the hash only for this bounded prefix.
    (maphash
     (lambda (hash entries)
       (let ((index (logand (or hash 0) (1- count))))
         (record-hash-join-spill-hash filter hash)
         (loop for cell on entries
               for entry = (car cell)
               do (check-for-interrupts)
                  (incf (aref charges index)
                        (hash-join-row-charge (hash-join-row-values entry)
                                              (hash-join-row-origins entry)
                                              (hash-join-row-presence entry)))
               unless (cdr cell)
                 do (setf (cdr cell) (aref groups index)
                          (aref groups index) entries)
                    (return))))
     buckets)
    (clrhash buckets)
    ;; At the jth opening, the remaining row charge is at most
    ;; (N-j+1)/N of the starting charge for N nonempty groups. The
    ;; initial reserve covers the first opening, and N writers plus
    ;; one group's share fit at the last.
    (dolist (index (sort (loop for index below count when (aref groups index) collect index)
                         #'> :key (lambda (index) (aref charges index))))
      (loop while (aref groups index)
            do (check-for-interrupts)
               (let* ((entry (pop (aref groups index)))
                      (row (hash-join-row-values entry))
                      (hash (hash-join-row-hash row slots types)))
                 (append-hash-join-partition partitions index hash row
                                             (hash-join-row-origins entry)
                                             (hash-join-row-presence entry) t))))))

(defun feed-hash-join-build (input slots types add-row spill-inputs keep-nulls-p)
  "Consume the initial build until exhaustion or until it spills."
  (loop
    (multiple-value-bind (row present origins toast presence) (sql-iterator-next input)
      (declare (ignore toast))
      (unless present
        (close-sql-iterator input)
        (return :probe))
      (let ((hash (hash-join-row-hash row slots types)))
        (when (and (or hash keep-nulls-p) (not (funcall add-row hash row origins presence)))
          (funcall spill-inputs hash row origins presence)
          (return :load-batch))))))

(defun load-hash-join-build-block (reader pending slots types add-row full-p)
  "Return the first pending row and the number admitted into this block."
  (loop with loaded of-type fixnum = 0 do
    (multiple-value-bind (row present origins toast presence)
        (if pending
            (values (hash-join-row-values pending) t (hash-join-row-origins pending)
                    nil (hash-join-row-presence pending))
            (sql-iterator-next reader))
      (declare (ignore toast))
      (unless present (return (values nil loaded)))
      (unless (funcall add-row (hash-join-row-hash row slots types) row origins presence)
        (return (values (or pending (retain-hash-join-row row origins presence t)) loaded)))
      (incf loaded)
      (setf pending nil)
      (when (funcall full-p) (return (values nil loaded))))))

(defun release-hash-join-match-map (map)
  (when map
    (close-query-match-map map)
    (when (query-match-map-pathname map)
      (delete-query-temp-file (query-match-map-pathname map)))))

(defun spill-hash-join-inputs (buckets build-batches probe-batches hash row origins presence
                               build build-slots keep-build-p probe probe-slots keep-probe-p types filter-p)
  ;; The negative filter is used only for non-preserved probes.
  (let ((filter (when filter-p
                  (make-array +hash-join-spill-filter-bits+ :element-type 'bit :initial-element 0)))
        (mask (1- (length build-batches))))
    (cond ((compact-hash-build-p buckets) (spill-compact-hash-build buckets build-batches filter))
          ((> (length build-batches) +hash-join-batch-count+)
           (drain-hash-join-build-table buckets build-batches build-slots types filter))
          (t (spill-hash-join-build-table buckets build-batches filter) (clrhash buckets)))
    (record-hash-join-spill-hash filter hash)
    (append-hash-join-partition build-batches (logand (or hash 0) mask) hash row origins presence t)
    (partition-hash-join-input build build-batches build-slots types
                               (lambda (key)
                                 (when (or key keep-build-p)
                                   (record-hash-join-spill-hash filter key)
                                   (logand (or key 0) mask)))
                               t)
    (partition-hash-join-input probe probe-batches probe-slots types
                               (lambda (key)
                                 (let ((index (logand (or key 0) mask)))
                                   (when (or keep-probe-p
                                             (and key (aref build-batches index)
                                                  (or (null filter)
                                                      (= 1 (sbit filter (hash-join-spill-filter-index key))))))
                                     index)))
                               nil)))

(declaim (inline probe-hash-join-entry next-hash-join-entry))

(defun probe-hash-join-entry (row origins presence entry key-test residual
                              build-left-p null-probe stats presence-cache output-row consume-pair)
  (when stats (incf (hash-join-stats-candidates stats)))
  (when (funcall key-test row (hash-join-row-values entry))
    (multiple-value-bind (joined present joined-origins toast joined-presence)
        (emit-hash-join-row row origins presence entry residual build-left-p presence-cache output-row consume-pair)
      (when present
        (when null-probe (setf (hash-join-row-matched-p entry) t))
        (values joined t joined-origins toast joined-presence)))))

(defun record-hash-join-spill-batches (stats batches)
  (when stats (incf (hash-join-stats-spill-batches stats) (length batches))))

(defun hash-join-repartition-bits (batch budget)
  "Choose up to three unused varying bits before opening the batch for replay."
  (let* ((build (hash-join-batch-build batch))
         (used (hash-join-batch-used-bits batch))
         (remaining (- +hash-join-max-partition-bits+ (logcount used))))
    (when (and build (hash-join-batch-probe batch)
               (> (hash-join-partition-charge build) budget)
               (plusp remaining)
               ;; With a hard quota, bounded replay avoids a second live copy.
               (not (and *query-temp-quota* (query-temp-quota-limit *query-temp-quota*))))
      (let ((available (logandc2 (hash-join-partition-varying-bits build) used))
            (needed (integer-length (1- (ceiling (hash-join-partition-charge build) (max 1 budget)))))
            (selected 0))
        (dotimes (i (min 3 remaining needed))
          (let ((lowest (logand available (- available))))
            (setf selected (logior selected lowest) available (logxor available lowest))))
        (unless (zerop selected) selected)))))

(defun repartition-hash-join-side (parent partitions slots types route build-p)
  (let ((reader (make-query-replay-reader (hash-join-partition-store parent))))
    (unwind-protect (partition-hash-join-input reader partitions slots types route build-p)
      (close-sql-iterator reader)))
  (close-hash-join-partition parent))

(defun repartition-hash-join-batch (batch bits build-slots probe-slots types preserve-probe-p adopt)
  (collect-hash-join-batches
   (logior bits (hash-join-batch-used-bits batch))
   (lambda (build probe)
     (repartition-hash-join-side
      (hash-join-batch-build batch) build build-slots types
      (lambda (hash) (hash-join-partition-index (or hash 0) bits)) t)
     (repartition-hash-join-side
      (hash-join-batch-probe batch) probe probe-slots types
      (lambda (hash)
        (let ((index (hash-join-partition-index (or hash 0) bits)))
          (when (or preserve-probe-p (and hash (aref build index))) index)))
      nil))
   adopt))

(defstruct hash-join-replay
  batches build-reader pending match-map)

(defun advance-hash-join-replay (replay)
  (close-hash-join-batch (first (hash-join-replay-batches replay)))
  (setf (hash-join-replay-build-reader replay) nil)
  (pop (hash-join-replay-batches replay)))

(defun prepare-hash-join-replay (replay memory-limit build-slots probe-slots types preserve-probe-p stats)
  (loop for batches = (hash-join-replay-batches replay)
        while batches
        for bits = (hash-join-repartition-bits (first batches) memory-limit)
        while bits
        do (repartition-hash-join-batch
            (first batches) bits build-slots probe-slots types preserve-probe-p
            (lambda (children)
              (record-hash-join-spill-batches stats children)
              (setf (hash-join-replay-batches replay) (nconc children (rest batches)))))))

(defun load-hash-join-replay (replay build-limit match-map-limit build-slots probe-slots types preserve-build-p
                              stats add-row full-p)
  "Load a replay block and report whether it contains the sealed batch's entire build."
  (loop
    (unless (hash-join-replay-build-reader replay)
      (prepare-hash-join-replay replay build-limit build-slots probe-slots types match-map-limit stats))
    (let ((batch (first (hash-join-replay-batches replay))))
      (unless batch (return (values :done nil)))
      (let* ((build (hash-join-batch-build batch))
             (probe (hash-join-batch-probe batch))
             (probe-store (and probe (hash-join-partition-store probe))))
        (when (and build (or probe-store preserve-build-p))
          (let* ((build-store (hash-join-partition-store build))
                 (first-block-p (null (hash-join-replay-build-reader replay))))
            (when first-block-p
              (setf (hash-join-replay-build-reader replay) (make-query-replay-reader build-store)))
            (multiple-value-bind (pending loaded)
                (load-hash-join-build-block (hash-join-replay-build-reader replay)
                                            (hash-join-replay-pending replay) build-slots types add-row full-p)
              (setf (hash-join-replay-pending replay) pending)
              (when (plusp loaded)
                (when stats (incf (hash-join-stats-build-blocks stats)))
                (let ((single-block-p
                        (and first-block-p (= loaded (query-row-spool-count (query-replay-store-spool build-store))))))
                  (when (and match-map-limit probe-store (not single-block-p)
                             (null (hash-join-replay-match-map replay)))
                    (setf (hash-join-replay-match-map replay)
                          (make-query-match-map match-map-limit t
                                                (query-row-spool-count (query-replay-store-spool probe-store)))))
                  (return (values (if probe-store :probe :unmatched-build)
                                  (and probe-store (make-query-replay-reader probe-store))
                                  single-block-p)))))))
        (close-sql-iterator (hash-join-replay-build-reader replay))
        (setf (hash-join-replay-build-reader replay) nil)
        (when (and match-map-limit probe-store)
          (let ((map (hash-join-replay-match-map replay)))
            (when map (query-match-map-finish map)))
          (return (values :unmatched (make-query-replay-reader probe-store))))
        (advance-hash-join-replay replay)))))

(defun close-hash-join-resources (probe build replay)
  (unwind-protect (close-sql-iterator probe)
    (unwind-protect (close-sql-iterator build)
      (when replay
        (unwind-protect (release-hash-join-match-map (hash-join-replay-match-map replay))
          (close-hash-join-batches (hash-join-replay-batches replay)))))))

(defun initial-hash-join-table (limit estimated-rows batch-count)
  ;; Allocate compact arrays only if row overhead alone predicts a spill.
  ;; A few wide rows can fit the ordinary table despite a large byte estimate.
  ;; Larger fanouts must free lists as writers open.
  (if (and estimated-rows (> (* estimated-rows (hash-join-row-charge #() nil nil)) limit)
           (>= limit 8192) (= batch-count +hash-join-batch-count+) (not *datum-origin-capture*))
      (bounded-hash-build limit estimated-rows)
      (make-hash-table :test #'eql)))

(defun add-hash-join-entry (table hash row origins presence replay-p preserve-p limit charged unmatched)
  "Return the new charge and unmatched cursor, or NIL to spill this tuple."
  (if (compact-hash-build-p table)
      (values (compact-hash-insert table hash row origins presence limit)
              (compact-hash-build-count table))
      (let ((total (+ charged (hash-join-row-charge row origins presence))))
        ;; Replay can process a single oversized tuple as its own block.
        (when (or (<= total limit) (and replay-p (zerop charged)))
          (let ((entry (retain-hash-join-row row origins presence replay-p)))
            (push entry (gethash hash table))
            (values total (if preserve-p (cons entry unmatched) unmatched)))))))

(defun hash-join-chain (table hash)
  (when (and table hash)
    (if (compact-hash-build-p table)
        (compact-hash-chain table hash)
        (gethash hash table))))

(defun next-hash-join-entry (table cursor unmatched-p)
  "Walk either a bucket chain or the preserved build side in reverse order."
  (if (compact-hash-build-p table)
      (when (and cursor (plusp cursor))
        (values (compact-hash-entry table cursor)
                (if unmatched-p (1- cursor)
                    (compact-hash-chain table (aref (compact-hash-build-hashes table) cursor) cursor))))
      (values (car cursor) (cdr cursor))))

(declaim (inline probe-hash-join-chain))

(defun probe-hash-join-chain (table cursor row origins presence key-test residual
                              build-left-p null-probe stats presence-cache output-row consume-pair)
  "Return the next cursor and this step's output. A pure aggregate can
consume a complete compact bucket without suspending between matches."
  (when (and consume-pair (not stats) (compact-hash-build-p table))
    (return-from probe-hash-join-chain
      (values nil nil (consume-compact-hash-chain table cursor row key-test build-left-p null-probe consume-pair))))
  (multiple-value-bind (entry rest) (next-hash-join-entry table cursor nil)
    (multiple-value-bind (joined present joined-origins toast joined-presence)
        (probe-hash-join-entry row origins presence entry key-test residual build-left-p
                               null-probe stats presence-cache output-row consume-pair)
      (when (and present null-probe (compact-hash-build-p table))
        (setf (sbit (compact-hash-build-matched table) cursor) 1))
      (values rest joined present joined-origins toast joined-presence))))

(defstruct hash-probe-key
  "Shared by the probe scan and its parent. A resident build can reject
misses before the scan decodes a row. A hit transfers its bucket cursor
to the parent for the normal equality and residual checks."
  slot scratch table chain)

(defun hash-probe-candidates (table row slots types probe-key)
  "Consume a page lookup once, or hash a normally decoded row. Detach
the scan's scratch UUID before a possible match can expose it."
  (let ((chain (or (and probe-key (shiftf (hash-probe-key-chain probe-key) nil))
                   (hash-join-chain table (hash-join-row-hash row slots types)))))
    (when (and chain probe-key) (setf (hash-probe-key-scratch probe-key) nil))
    chain))

(defun publish-hash-build (phase probe-key buckets stats charged preserve-probe-p)
  "Expose only a complete resident build. An empty table needs no probe
key evaluation unless unmatched probe rows are required."
  (when (eq phase :probe)
    (when probe-key (setf (hash-probe-key-table probe-key) buckets))
    (when (and stats (plusp charged)) (incf (hash-join-stats-build-blocks stats)))
    (unless (or buckets preserve-probe-p) (return-from publish-hash-build :done)))
  phase)

(defun hash-join-build-limits (memory-limit estimated-build-bytes preserve-probe-width)
  "Reserve match tracking and spill buffers before sizing each build phase."
  (let* ((filter-p (hash-join-spill-filter-p memory-limit preserve-probe-width))
         (match-map-limit (when preserve-probe-width (max 1 (floor memory-limit 8))))
         (replay-limit (hash-join-replay-build-memory memory-limit match-map-limit))
         (build-limit (hash-join-initial-build-memory memory-limit preserve-probe-width))
         (batch-count (hash-join-initial-batch-count memory-limit estimated-build-bytes replay-limit filter-p)))
    (values filter-p match-map-limit replay-limit build-limit batch-count)))

(defun make-hash-join-iterator (probe build probe-slots build-slots types
                                &key consume-pair probe-key output-row residual preserve-probe-width preserve-build-width build-left-p stats estimated-build-bytes estimated-build-rows
                                  (memory-limit (effective-query-work-memory-bytes)))
  "Own both inputs and spill files. OUTPUT-ROW is borrowed until the next pull or close.
With :COUNT-ONLY output, RESIDUAL takes logical left and right rows and
the iterator returns a count marker for each match or null extension.
CONSUME-PAIR drains a pure equijoin in one pull, including null-extended rows."
  (when (and consume-pair (or residual (eq output-row :count-only)))
    (error "Hash pair consumption requires a pure equijoin without count markers"))
  (multiple-value-bind (filter-p match-map-limit replay-limit build-limit batch-count)
      (hash-join-build-limits memory-limit estimated-build-bytes preserve-probe-width)
    (let ((key-test (bind-hash-join-key-test probe-slots build-slots types))
          (buckets nil) (phase :build) (charged 0) (replay nil)
          (active-probe probe) (unmatched-build nil) (presence-cache (list nil))
          (single-block-batch-p nil)
          (null-build (when preserve-probe-width
                        (make-hash-join-row :values (make-array preserve-probe-width :initial-element +null+)
                                            :presence #())))
          (null-probe (when preserve-build-width (make-array preserve-build-width :initial-element +null+)))
          (probe-row nil) (probe-origins nil) (probe-presence nil) (chain nil) (probe-index -1) (matched-p nil))
      (labels ((add-row (hash row origins presence)
                 (unless buckets (setf buckets (initial-hash-join-table build-limit estimated-build-rows batch-count)))
                 (multiple-value-bind (total cursor)
                     (add-hash-join-entry buckets hash row origins presence (eq phase :load-batch)
                                          null-probe build-limit charged unmatched-build)
                   (when total
                     (when stats (setf (hash-join-stats-peak-build-bytes stats)
                                       (max total (hash-join-stats-peak-build-bytes stats))))
                     (setf unmatched-build cursor charged total))))
               (spill-inputs (hash row origins presence)
                 (setf unmatched-build nil)
                 (collect-hash-join-batches
                  (1- batch-count)
                  (lambda (build-batches probe-batches)
                    (spill-hash-join-inputs (shiftf buckets nil) build-batches probe-batches
                                            hash row origins presence build build-slots preserve-build-width
                                            probe probe-slots
                                            preserve-probe-width types filter-p))
                  (lambda (batches)
                    (setf replay (make-hash-join-replay :batches batches))
                    (record-hash-join-spill-batches stats batches))
                  batch-count)
                 ;; Size the replay table from its own build blocks.
                 (setf active-probe nil phase :load-batch build-limit replay-limit))
               (build-table ()
                 (setf phase (feed-hash-join-build build build-slots types #'add-row #'spill-inputs preserve-build-width))
                 (setf phase (publish-hash-build phase probe-key buckets stats charged preserve-probe-width)))
               (load-batch ()
                 (unless buckets (setf buckets (make-hash-table :test #'eql)))
                 (clrhash buckets)
                 (setf charged 0 unmatched-build nil)
                 (multiple-value-setq (phase active-probe single-block-batch-p)
                   (load-hash-join-replay replay build-limit match-map-limit build-slots probe-slots types
                                          preserve-build-width stats #'add-row
                                          (lambda () (>= charged build-limit))))
                 (setf probe-index -1))
               (finish-block ()
                 (when single-block-batch-p (advance-hash-join-replay replay))
                 (setf phase (if replay :load-batch :done)))
               (read-probe ()
                 (multiple-value-bind (row present origins toast presence) (sql-iterator-next active-probe)
                   (declare (ignore toast))
                   (setf probe-row row probe-origins origins probe-presence presence matched-p nil)
                   (if present
                       (progn (incf probe-index) t)
                       (progn (close-sql-iterator active-probe) (setf active-probe nil)))))
               (next-row ()
                 (flet ((unmatched (row origins presence entry)
                          (multiple-value-bind (joined present joined-origins toast joined-presence)
                              (emit-hash-join-row row origins presence entry nil build-left-p presence-cache output-row consume-pair)
                            (unless consume-pair
                              (return-from next-row (values joined present joined-origins toast joined-presence))))))
                   (loop
                     (check-for-interrupts)
                     (let ((match-map (and replay (hash-join-replay-match-map replay))))
                       (ecase phase
                         (:build (build-table))
                         (:load-batch (load-batch))
                         (:done (setf output-row nil) (return))
                         (:unmatched-build
                          (multiple-value-bind (entry rest) (next-hash-join-entry buckets unmatched-build t)
                            (setf unmatched-build rest)
                            (cond ((null entry) (finish-block))
                                  ((not (hash-join-row-matched-p entry))
                                   (unmatched null-probe nil #() entry)))))
                         (:unmatched
                          (if (read-probe)
                              (unless (and match-map (query-match-map-matched-p match-map probe-index))
                                (unmatched probe-row probe-origins probe-presence null-build))
                              (progn
                                (release-hash-join-match-map match-map)
                                (setf (hash-join-replay-match-map replay) nil phase :load-batch)
                                (advance-hash-join-replay replay))))
                         (:probe
                          (cond (chain
                                 (multiple-value-bind (rest row present origins toast presence)
                                     (probe-hash-join-chain buckets chain probe-row probe-origins probe-presence
                                                            key-test residual build-left-p null-probe stats
                                                            presence-cache output-row consume-pair)
                                   (setf chain rest)
                                   (when present
                                     (when (and match-map (not matched-p)) (query-match-map-mark match-map probe-index))
                                     (setf matched-p t)
                                     (unless consume-pair (return (values row t origins toast presence))))))
                                ((and null-build (or (not replay) single-block-batch-p) probe-row (not matched-p))
                                 (setf matched-p t)
                                 (unmatched probe-row probe-origins probe-presence null-build))
                                ((read-probe)
                                 (when (and match-map (= probe-index (query-match-map-count match-map)))
                                   (query-match-map-append match-map))
                                 (setf chain (hash-probe-candidates buckets probe-row probe-slots types probe-key)))
                                (null-probe (setf phase :unmatched-build))
                                (t (finish-block)))))))))
               (close-join ()
                 (when probe-key (setf (hash-probe-key-table probe-key) nil (hash-probe-key-chain probe-key) nil))
                 (setf phase :done output-row nil buckets nil chain nil unmatched-build nil
                       probe-row nil probe-origins nil probe-presence nil)
                 (unwind-protect (close-hash-join-resources probe build replay)
                   (setf replay nil active-probe nil))))
        (make-sql-iterator #'next-row #'close-join)))))
