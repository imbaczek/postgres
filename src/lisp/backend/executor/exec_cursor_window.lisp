;;;; exec_cursor_window.lisp -- resumable WindowAgg output.
(in-package #:pg)

(defun prepare-window-range-bound (bound key-type part)
  "Evaluate an offset once and retain the exact B-tree support procedure."
  (when (consp bound)
    (let* ((expression (second bound))
           (value (eval-expr expression #()))
           (signature (list key-type key-type (expr-type expression) :bool :bool))
           (routine (find-scalar-builtin-signature "in_range" signature)))
      (when (eq value +null+)
        (ereport "22004" "frame ~a offset must not be null" part))
      (unless routine (error "Missing admitted RANGE support for ~s" signature))
      (list (first bound) value (scalar-builtin-evaluator routine)))))

(defun window-range-bound-accepts-p (bound key current direction start-p)
  "Use peer ordering for CURRENT ROW and NULLs, otherwise call in_range."
  (if (or (null bound) (eq key +null+) (eq current +null+))
      (let ((comparison (order-key-compare key current direction)))
        (if start-p (>= comparison 0) (<= comparison 0)))
      (let* ((descending-p (order-descending-p direction))
             (subtract-p (not (eq descending-p (eq (first bound) :preceding))))
             (less-p (if descending-p start-p (not start-p))))
        (funcall (third bound) key current (second bound) subtract-p less-p))))

(defun window-output-item (item)
  "Keep the immutable key and give projection a private writable row."
  (let ((row (cdr item)))
    (cons (car item) (if (scalar-replay-row-p row) (copy-seq row) (copy-query-sort-value row)))))

(defun window-lookup-item (item)
  "A lookup can expose values to expressions, but never writes an output slot.
Scalar payloads survive a spill unchanged. Detach mutable values first."
  (if (scalar-replay-row-p (cdr item)) item (cons (car item) (copy-query-sort-value (cdr item)))))

(defun make-window-partition-reader (store &key bookmark-p (mode :keys))
  "Borrow partition keys for comparisons and give projection its own row.
Ordinary replay must copy the entire payload for writable consumers. Here
the CAR of each output item is read-only. The store owns these readers
and their borrowed keys until partition close. Lookups also need source
presence and detached mutable values for expression evaluation.
On packed runs and scalar RANGE entries, keys and lookup rows expire on this reader's
next pull. Only output rows may escape or be modified. As with ordinary
replay, BOOKMARK-P :BORROW permits reusing the last captured position."
  (let* ((spool (query-replay-store-spool store))
         (sealed-p (query-row-spool-sealed-p spool))
         (index 0)
         (scalar-item nil))
    (unless (and sealed-p (query-replay-store-memory-rows store) (zerop (query-replay-store-first-index store)) (replay-presence-pair-p store))
      (return-from make-window-partition-reader
        (make-query-replay-reader store :bookmark-p bookmark-p
                                        :copy-resident-row (if (eq mode :output) #'window-output-item #'window-lookup-item)
                                        :row-mode (cond ((and (not (eq mode :output))
                                                              (query-replay-store-fetch-entry store)) :read-only)
                                                        ((eq mode :lookup) :copy-slots))
                                        :values-only-p (eq mode :keys)
                                        :borrow-memory-p (and sealed-p (eq mode :keys)))))
    (let ((position-cell (when (eq bookmark-p :borrow) (cons nil nil)))
          (reader
            (make-sql-iterator
             (lambda ()
               (when (query-replay-store-closed-p store)
                 (error "Cannot read a closed query replay store"))
               ;; A slide can replace the vector between pulls.
               (let ((rows (query-replay-store-memory-rows store)))
                 (when (< index (length rows))
                   (let* ((entry (aref rows index))
                          (item (car entry)))
                     (incf index)
                     ;; Only ordered terminal RANGE entries omit the one-column
                     ;; key vector. Mutable storage is private to this reader.
                     (unless (vectorp (car item))
                       (setf item (expand-window-scalar-key item (unless (eq mode :output) scalar-item))
                             scalar-item item))
                     (ecase mode (:output (values (window-output-item item) t nil nil (copy-query-sort-value (cdr entry))))
                            (:lookup (values (window-lookup-item item) t nil nil (cdr entry)))
                            (:keys (values item t))))))))))
      (push reader (query-replay-store-readers store))
      (values reader
              (when bookmark-p
                (lambda (&optional (bookmark nil restore-p))
                  (if restore-p (setf index (car bookmark)) (capture-replay-bookmark index nil position-cell))))))))

(defun make-window-range-bound-seeker (store bound key-slot direction start-p)
  "Advance one RANGE boundary. Its bookmark expires on the next seek.
Callers use the ordinal or restore another reader before advancing this
boundary again. Head and tail have independent readers."
  (multiple-value-bind (reader position) (make-window-partition-reader store :bookmark-p :borrow)
    (let ((bookmark nil) (key nil) (present nil))
      (labels ((advance ()
                 (setf bookmark (funcall position))
                 (multiple-value-bind (row row-p) (sql-iterator-next reader)
                   (setf present row-p key (when row-p (aref (car row) key-slot))))))
        (lambda (current)
          (unless bookmark (advance))
          (loop while (and present
                           (eq (not (null (window-range-bound-accepts-p bound key current direction start-p)))
                               (not start-p)))
                do (advance))
          bookmark)))))

(defun window-filter-replayable-p (filter)
  "Recognize predicates that can be reevaluated from a values-only frame row.
Match nodeWindowAgg's exclusion of volatile expressions and subplans. The
values-only reader also rules out expressions that need source presence."
  (not (some-local-plan-expression
        (lambda (node walk)
          (declare (ignore walk))
          (not (member (first node) '(:col :const :bool :parameter
                                      :binop :unary :cast :and :or :not
                                      :is-null :is-bool))))
        filter)))

(defun bind-moving-aggregate-value (descriptor)
  "Return a values-only argument reader when inverse transitions are safe.
The window expression binder admits only replayable computations. COUNT
also accepts any direct column or constant because it only tests for NULL."
  (let ((input (getf descriptor :input)))
    (when (and (not (getf descriptor :aggregate-sort))
               (window-filter-replayable-p (getf descriptor :aggregate-filter)))
      (case (getf descriptor :kind)
        (:count (constantly t))
        (:count-expr
         (if (member (first input) '(:col :const))
             (make-simple-routine-expression-evaluator input :row)
             (bind-integer-aggregate-expression input t)))
        ((:sum :avg :min :max)
         (when (member (expr-type input) '(:int2 :int4 :int8))
           (bind-integer-aggregate-expression input t)))))))

(declaim (inline adjust-window-integer-sum))

(defun adjust-window-integer-sum (total value type direction)
  "Match C's checked addition and wrapping inverse for moving int2/int4 SUM and AVG."
  (let ((updated (if (plusp direction) (+ total value) (- total value))))
    (cond ((or (not (eq type :int8)) (typep updated '(signed-byte 64))) updated)
          ((minusp direction) (sql-wrap-signed-int64 updated))
          (t (ereport "22003" "bigint out of range")))))

(defun bind-moving-aggregate-input (descriptor)
  "Like advance_windowaggregate, apply FILTER before evaluating the argument.
Return NIL if an entering or leaving row would need general frame replay."
  (let ((read-value (bind-moving-aggregate-value descriptor))
        (filter (getf descriptor :aggregate-filter)))
    (if (and read-value filter)
        (let ((test (or (bind-integer-row-comparison filter)
                        (lambda (row) (aggregate-filter-passes-p filter row)))))
          (lambda (row) (if (funcall test row) (funcall read-value row) +null+)))
        read-value)))

(defun window-frame-head-moves-p (frame)
  (if (eq (first frame) :range-offset)
      (not (eq (third frame) :unbounded-preceding))
      (eq (third frame) :current)))

(defun moving-window-extrema-capacity (functions size &optional spool)
  "Divide the remaining work memory among signed 64-bit candidate queues.
Zero means no queues are needed. NIL means replay is required, including
lazy stores whose retained rows can still grow."
  (let ((queues (count-if (lambda (item) (member (getf item :kind) '(:min :max))) functions)))
    (cond ((zerop queues) 0)
          (size
           (let* ((bytes (if spool
                             (- (query-row-spool-memory-limit spool) (query-row-spool-memory-bytes spool))
                             (effective-query-work-memory-bytes)))
                  (capacity (min size (floor (- (floor bytes queues) 128) 8))))
             (when (plusp capacity) capacity))))))

(defun moving-window-extrema-fit-p (functions size &optional spool)
  "Only price inverse transitions when even a partition-wide frame fits."
  (let ((capacity (moving-window-extrema-capacity functions size spool)))
    (and capacity (or (zerop capacity) (= capacity size)))))

(defun make-moving-window-extremum (kind size)
  "Keep up to SIZE candidates, including ties in arrival order.
Signal overflow to the bounded aggregator only after removing dominated
values. COUNT is the non-NULL frame count, reset on disjoint frames."
  (let ((queue (make-array size :element-type '(signed-byte 64)))
        (minimum-p (eq kind :min))
        (head 0) (used 0))
    (labels ((slot (index)
               (let ((offset (+ head index)))
                 (if (< offset size) offset (- offset size)))))
      (lambda (value direction count)
        (cond ((plusp direction)
               (when (= count 1) (setf head 0 used 0))
               (loop while (and (plusp used)
                                (let ((last (aref queue (slot (1- used)))))
                                  (if minimum-p (< value last) (> value last))))
                     do (decf used))
               (when (= used size) (throw 'window-extrema-full nil))
               (setf (aref queue (slot used)) value)
               (incf used))
              ((= value (aref queue head))
               (setf head (slot 1))
               (decf used)))
        (if (plusp used) (aref queue head) +null+)))))

(defun adjust-integer-window-frame (reader rows input-readers transitions counts totals direction)
  "Add or remove rows using a count, a sum type or an extremum queue."
  (declare (type simple-vector input-readers transitions counts totals))
  (dotimes (index rows)
    (multiple-value-bind (item present) (sql-iterator-next reader)
      (unless present (error "Window frame exceeded its partition"))
      (loop for read-value across input-readers for transition across transitions for slot from 0
            for value = (funcall read-value (cdr item))
            unless (eq value +null+)
              do (incf (aref counts slot) direction)
                 (when transition
                   (setf (aref totals slot)
                         (if (functionp transition)
                             (funcall transition value direction (aref counts slot))
                             (adjust-window-integer-sum (aref totals slot) value transition direction))))))))

(defun make-invertible-window-range-aggregator (store aggregates input-readers capacity)
  "Maintain counts, integer sums, averages and extrema with one forward reader per boundary.
The caller consumes the borrowed result vector before advancing either reader."
  (multiple-value-bind (entering enter-position)
      (make-window-partition-reader store :bookmark-p t)
    (multiple-value-bind (leaving leave-position)
        (make-window-partition-reader store :bookmark-p t)
      (let* ((transitions (map 'simple-vector (lambda (item)
                                                ;; AVG returns numeric even with a checked int8 accumulator.
                                                (case (getf item :kind)
                                                  ((:min :max)
                                                   (make-moving-window-extremum
                                                    (getf item :kind) capacity))
                                                  (:sum (getf item :type))
                                                  (:avg (if (eq (expr-type (getf item :input)) :int8)
                                                            :numeric :int8))))
                               aggregates))
             (averages (map 'simple-vector (lambda (item) (eq (getf item :kind) :avg)) aggregates))
             (counts (make-array (length aggregates) :initial-element 0))
             (totals (make-array (length aggregates) :initial-element 0))
             (results (make-array (length aggregates)))
             (head nil) (next 0))
        (values
         (lambda (head-bookmark tail)
           (let ((new-head (car head-bookmark)))
             (cond ((or (null head) (>= new-head next))
                    ;; Disjoint frames can discard all old state without reading it.
                    (fill counts 0)
                    (fill totals 0)
                    (funcall enter-position head-bookmark)
                    (funcall leave-position head-bookmark)
                    (setf next new-head))
                   ((> new-head head)
                    (adjust-integer-window-frame leaving (- new-head head) input-readers transitions counts totals -1)))
             (setf head new-head)
             (when (> tail next)
               (adjust-integer-window-frame entering (- tail next) input-readers transitions counts totals 1)
               (setf next tail))
             (loop for average-p across averages for slot from 0
                   for count across counts for total across totals for transition across transitions
                   do (setf (aref results slot)
                            (cond ((not transition) count)
                                  ((zerop count) +null+)
                                  (average-p (sql-numeric-division total count))
                                  (t total))))
             results))
         entering leaving)))))

(defun make-replaying-window-aggregator (store aggregates)
  (multiple-value-bind (reader position)
      (make-window-partition-reader store :bookmark-p t :mode :lookup)
    (let ((head nil) (next 0)
                     (transition (make-window-transition :read-inputs (bind-window-aggregate-inputs aggregates))))
      (values
       (lambda (head-bookmark tail)
         (unless (eql head (car head-bookmark))
           (reset-window-aggregates transition aggregates)
           (setf head (car head-bookmark) next head)
           (funcall position head-bookmark))
         (loop while (< next tail)
               do (multiple-value-bind (item present row-origins toast presence) (sql-iterator-next reader)
                    (declare (ignore toast))
                    (unless present (error "Window frame exceeded its partition"))
                    (let ((*query-row-origins* row-origins)
                          (*query-row-presence* presence))
                      (step-window-aggregates transition aggregates (cdr item))))
                  (incf next))
         (values (aggregate-transition-results (window-transition-states transition) aggregates nil)
                 (window-transition-origins transition)))
       (lambda () (close-aggregate-transition-states (window-transition-states transition)))))))

(defun make-bounded-window-aggregator (store aggregates readers capacity)
  "Replay from the current head only if a candidate queue fills.
Wide frames can have few candidates after FILTER, NULLs and domination.
Only replayable inputs reach this path, so a partially advanced frame
can be discarded and evaluated again without duplicating side effects.
The partition store owns the inverse readers. Close them early on a switch
to release spill streams and buffers before opening the replay reader."
  (multiple-value-bind (step entering leaving)
      (make-invertible-window-range-aggregator store aggregates readers capacity)
    (if (or (zerop capacity) (= capacity (query-row-spool-count (query-replay-store-spool store))))
        step
        (let ((close nil))
          (values
           (lambda (head tail)
             (block advance
               (unless close
                 (catch 'window-extrema-full
                   (return-from advance (funcall step head tail)))
                 (setf step nil)
                 (unwind-protect (close-sql-iterator entering) (close-sql-iterator leaving))
                 (multiple-value-setq (step close) (make-replaying-window-aggregator store aggregates)))
               (funcall step head tail)))
           (lambda () (when close (funcall close))))))))

(defun make-window-frame-aggregator (store aggregates moving-head-p)
  "Reuse an append-only prefix, use exact inverse steps, or replay from the head."
  (when (every (lambda (descriptor)
                 (and (eq (getf descriptor :kind) :count)
                      (not (getf descriptor :aggregate-filter))))
               aggregates)
    (let ((results (make-array (length aggregates))))
      (return-from make-window-frame-aggregator
        (lambda (head tail)
          (fill results (max 0 (- tail (car head))))))))
  (when moving-head-p
    (let* ((spool (query-replay-store-spool store))
           (size (and (query-replay-store-eof-p store) (query-row-spool-count spool)))
           (capacity (moving-window-extrema-capacity aggregates size spool))
           (readers (map 'simple-vector #'bind-moving-aggregate-input aggregates)))
      (when (and capacity (every #'identity readers))
        (return-from make-window-frame-aggregator
          (make-bounded-window-aggregator store aggregates readers capacity)))))
  (make-replaying-window-aggregator store aggregates))

(defun window-item-transferable-p (item)
  "Stage decoration owns both vectors, but mutable slots can belong to the source."
  (and (scalar-replay-row-p (car item)) (scalar-replay-row-p (cdr item))))

(defun window-sort-partition-bounds (index start key-count)
  "Find the end of one partition without decoding any row payload.
The integer window run sorts on the partition prefix first. Equal keys
are contiguous even when the remaining order key is descending."
  (let* ((indices (compact-sort-index-indices index))
         (run (compact-sort-index-run index))
         (end (length indices)))
    (assert (and (<= 0 key-count 2) (or (< key-count 2) (compact-sort-run-trailing run))))
    (when (zerop key-count)
      (return-from window-sort-partition-bounds (values end #())))
    (let* ((leading (compact-sort-run-leading run))
           (trailing (when (= key-count 2) (compact-sort-run-trailing run)))
           (first (aref indices start))
           (a (aref leading first))
           (b (when trailing (aref trailing first)))
           (next (1+ start)))
      (flet ((same-p (ordinal)
               (let ((i (aref indices ordinal)))
                 (and (= a (aref leading i))
                      (or (not trailing) (= b (aref trailing i)))))))
        (when (and (< next end) (same-p next))
          (incf next)
          (loop while (< next end)
                for mid = (ash (+ next end) -1)
                do (if (same-p mid) (setf next (1+ mid)) (setf end mid))))
        (values next (if trailing (vector a b) (vector a)))))))

(defun adopt-window-sort-items (source cursor key-count)
  "Expose an ordinary resident sort as a sequence of sealed partitions.
The sequential reader relinquishes its list before the first transfer.
An ordered run already holds replay entries (row . presence). Ordinary
sorts supply metadata vectors that still need to be unpacked.
Readers detach mutable values. As with a packed run, only stateless
relative lookups can slide the store and reuse its readers."
  (close-sql-iterator source)
  (labels ((row (item) (if (consp item) (car item) (query-sort-item-row item)))
           (take-partition ()
             (let* ((items (car cursor))
                    (key (if (zerop key-count) #() (subseq (car (row (first items))) 0 key-count)))
                    (count (1+ (loop for item in (rest items)
                                     while (or (zerop key-count)
                                               (window-key-prefix-equal-p key (car (row item)) key-count))
                                     do (check-for-interrupts)
                                     count t)))
                    (entries (make-array count)))
               (dotimes (i count)
                 (check-for-interrupts)
                 (let ((item (pop (car cursor))))
                   (setf (svref entries i)
                         (if (consp item) item (cons (query-sort-item-row item) (query-sort-item-with-metadata-presence item))))))
               (values entries key))))
    (multiple-value-bind (entries key) (take-partition)
      (let ((store (make-indexed-replay-view (length entries) entries)))
        (values store key
                (when (car cursor)
                  (lambda ()
                    (when (car cursor)
                      ;; No reader can return to the exhausted partition.
                      (setf (query-replay-store-memory-rows store) nil)
                      (let ((next (take-partition)))
                        (setf (query-replay-store-memory-rows store) next
                              (query-row-spool-count (query-replay-store-spool store)) (length next))
                        t)))))))))

(defun adopt-window-sort-index (source cursor key-count)
  "Hand each partition a sealed slice with local, zero-based bookmarks.
Closing the sequential iterator leaves the immutable run with CURSOR.
The third value can slide the view if all readers will be repositioned."
  (let ((index (car cursor))
        (start (cdr cursor))
        (envelope nil))
    (when (zerop start) (close-sql-iterator source))
    (labels ((bounds ()
               (setf start (cdr cursor))
               (multiple-value-bind (end key) (window-sort-partition-bounds index start key-count)
                 (setf (cdr cursor) end)
                 (when (= end (length (compact-sort-index-indices index)))
                   (setf (car cursor) nil))
                 (values (- end start) key)))
             (fetch (ordinal scratch)
               (let ((item (compact-sort-index-item index (+ start ordinal)
                                                    (if scratch (car scratch) envelope) scratch)))
                 (if scratch (setf (car scratch) item) (setf envelope item))
                 (cons (query-sort-item-row item) (query-sort-item-with-metadata-presence item)))))
      (multiple-value-bind (count key) (bounds)
        (let ((store (make-indexed-replay-view count #'fetch)))
          (values store key
                  (when (car cursor)
                    (lambda ()
                      (when (car cursor)
                        (setf (query-row-spool-count (query-replay-store-spool store)) (bounds))
                        t)))))))))

(defconstant +window-partition-block-rows+ 32)

(defun fill-flat-window-partition (store moving-functions)
  "Keep fixed-width keys, rows and source presence together in blocks.
The general replay store retains several vectors and conses per row. Only
immediate values fit this charge. Try packing after one full block, leaving
small partitions alone. On a type change or overflow, restore the prefix
to ordinary replay without re-evaluating the partition source."
  (ensure-query-replay-row store (1- +window-partition-block-rows+))
  (when (or (query-replay-store-eof-p store) (query-row-spool-pathname (query-replay-store-spool store)))
    (return-from fill-flat-window-partition nil))
  (let* ((spool (query-replay-store-spool store))
         (sample (aref (query-replay-store-memory-rows store) 0))
         (first (car sample))
         (presence (not (null (cdr sample))))
         (limit (query-row-spool-memory-limit spool))
         (keys (length (car first)))
         (width (length (cdr first)))
         (extra (if (simple-vector-p (cdr sample)) (length (cdr sample)) 0))
         (stride (+ keys width extra))
         (block-size (* +window-partition-block-rows+ stride))
         ;; Allow for the aligned vector header and growth of the block directory.
         (block-bytes (+ 64 (* 8 block-size)))
         (used 512)
         (blocks (make-array 8 :adjustable t :fill-pointer 0))
         (count 0))
    (unless (and (plusp stride) (<= (+ used block-bytes (query-row-spool-memory-bytes spool)) limit))
      (return-from fill-flat-window-partition nil))
    (labels ((pack (item active)
               (unless (and (= keys (length (car item))) (= width (length (cdr item)))
                            (window-inline-integers-p (car item)) (window-inline-integers-p (cdr item))
                            (if presence (and (window-inline-integers-p active) (= extra (length active))) (null active)))
                 (return-from pack nil))
               (multiple-value-bind (number slot) (floor count +window-partition-block-rows+)
                 (let ((offset (* stride slot)))
                   (when (zerop offset)
                     (when (> (+ used block-bytes) limit) (return-from pack nil))
                     (vector-push-extend (make-array block-size) blocks)
                     (incf used block-bytes))
                   (let ((block (aref blocks number)))
                     (replace block (car item) :start1 offset)
                     (replace block (cdr item) :start1 (+ offset keys))
                     (when active (replace block active :start1 (+ offset keys width)))))
                 (incf count)))
             (fetch (index scratch)
               (multiple-value-bind (number slot) (floor index +window-partition-block-rows+)
                 (let* ((offset (* stride slot))
                        (block (aref blocks number))
                        (entry (or (car scratch)
                                   (cons (cons (make-array keys) (make-array width))
                                         (when presence (make-array extra))))))
                   (replace (caar entry) block :start2 offset)
                   (replace (cdar entry) block :start2 (+ offset keys))
                   (when presence (replace (cdr entry) block :start2 (+ offset keys width)))
                   (when scratch (setf (car scratch) entry))
                   entry)))
             (restore-prefix ()
               (setf (query-row-spool-memory-limit spool) (max 1 (- limit used)))
               (dotimes (number (length blocks))
                 (check-for-interrupts)
                 (loop for index from (* number +window-partition-block-rows+)
                         below (min count (* (1+ number) +window-partition-block-rows+))
                       for entry = (fetch index nil)
                       do (append-query-replay-row store (car entry) nil (cdr entry) t))
                 ;; The directory remains live until the last block is gone.
                 (setf (aref blocks number) nil)
                 (incf (query-row-spool-memory-limit spool) (* 8 block-size)))
               (setf blocks nil (query-row-spool-memory-limit spool) limit)))
      (loop for entry across (query-replay-store-memory-rows store)
            unless (pack (car entry) (cdr entry)) do (return-from fill-flat-window-partition nil))
      (setf (query-row-spool-rows spool) nil
            (query-row-spool-count spool) 0
            (query-row-spool-memory-bytes spool) 0
            (query-replay-store-memory-rows store) (make-array 0 :adjustable t :fill-pointer 0))
      (loop
        (multiple-value-bind (item present origins toast active)
            (sql-iterator-next (query-replay-store-producer store))
          (declare (ignore toast))
          (unless present
            ;; Prefer ordinary replay when packing would take away a
            ;; guaranteed partition-wide queue and risk quadratic replay.
            (setf (query-row-spool-memory-bytes spool) used)
            (when (and moving-functions
                       (not (moving-window-extrema-fit-p moving-functions count spool))
                       (moving-window-extrema-fit-p moving-functions count)
                       (every #'bind-moving-aggregate-input moving-functions))
              ;; Even ordinary rows might fit alone but crowd out the queues.
              (spill-query-replay-rows spool (fetch 0 nil))
              (restore-prefix))
            (seal-query-replay-store store)
            (when blocks
              (setf (query-row-spool-count spool) count
                    (query-replay-store-memory-rows store) nil
                    (query-replay-store-fetch-entry store) #'fetch))
            (return t))
          (unless (pack item active)
            (restore-prefix)
            (append-query-replay-row store item origins active (window-item-transferable-p item))
            (return nil)))))))

(defun window-inline-integers-p (row)
  (and (simple-vector-p row)
       (loop for value across row always (or (typep value 'fixnum) (eq value +null+)))))

(defun make-window-partition-store-reader (source key-count &key indexed-p lazy-p sorted-index moving-functions)
  "Transfer one bounded partition store, pulling remaining rows on demand when LAZY-P.
Only the row crossing a partition boundary needs to retain its metadata
outside the replay store. Decoration owns the row and its immutable key."
  (let ((pending nil))
    (labels ((read-source ()
               (if pending
                   (destructuring-bind (row origins presence) (shiftf pending nil)
                     (values row t origins nil presence))
                   (sql-iterator-next source)))
             (next-row (key)
               (multiple-value-bind (row present origins toast presence) (sql-iterator-next source)
                 (declare (ignore toast))
                 (when present
                   (if (or (zerop key-count) (window-key-prefix-equal-p key (car row) key-count))
                       (values row t origins nil presence
                               (when (window-item-transferable-p row) :owned-replay-row))
                       (progn (setf pending (list row origins presence)) nil))))))
      (lambda ()
        (sb-sys:without-interrupts
          (multiple-value-bind (first present origins toast presence)
              (sb-sys:with-local-interrupts (read-source))
            (declare (ignore toast))
            (cond
              ((consp (car sorted-index))
               (sb-sys:with-local-interrupts
                 (adopt-window-sort-items source sorted-index key-count)))
              ((car sorted-index)
               (assert (and (or present (plusp (cdr sorted-index))) (not *datum-origin-capture*)))
               (adopt-window-sort-index source sorted-index key-count))
              (present
               (let* ((key (subseq (car first) 0 key-count))
                      (producer (make-sql-iterator (lambda () (next-row key))))
                      (store (make-query-replay-store producer (effective-query-work-memory-bytes)
                                                      nil t (or indexed-p lazy-p)))
                      (complete nil))
                 (unwind-protect
                      (progn
                        (sb-sys:with-local-interrupts
                          (append-query-replay-row store first origins presence (window-item-transferable-p first))
                          (unless (or lazy-p
                                      (and (plusp key-count) (not indexed-p) (replay-presence-pair-p store)
                                           (fill-flat-window-partition store moving-functions)))
                            (ensure-query-replay-row store nil)))
                        (setf complete t)
                        (values store key))
                   (unless complete (close-query-replay-store store))))))))))))

(defun window-row-value-function-p (descriptor)
  (member (getf descriptor :kind) '(:lead :lag :first-value :last-value :nth-value)))

(defun window-ranking-function-p (function)
  (member (getf function :kind) '(:row-number :rank :dense-rank)))

(defun window-frame-function-p (function)
  (not (or (window-distribution-function-p function)
           (window-row-value-function-p function))))

(defun window-aggregate-descriptor-p (function)
  (and (window-frame-function-p function) (not (window-ranking-function-p function))))

(defun scan-window-nonnull-values (cache start direction remaining fetch eligible-p evaluate)
  "Cache each row's first nullness result, and re-evaluate a cached nonnull target."
  (loop for index = start then (+ index direction)
        for status = (if (and cache (<= 0 index (1- (query-match-map-count cache))))
                         (query-match-map-byte cache index) 0)
        do (cond ((and (not eligible-p) (= status 1)))
                 ((and (not eligible-p) (= status 2) (> remaining 1)) (decf remaining))
                 (t
                  (multiple-value-bind (row present origins toast presence) (funcall fetch index)
                    (declare (ignore toast))
                    (unless (and present (or (not eligible-p) (funcall eligible-p index row)))
                      (return (values +null+ nil nil)))
                    (case status
                      (0 (multiple-value-bind (value origin) (funcall evaluate row origins presence)
                           (when cache
                             (loop while (<= (query-match-map-count cache) index)
                                   do (query-match-map-append cache))
                             (query-match-map-mark cache index (if (eq value +null+) 1 2)))
                           (when (and (not (eq value +null+)) (zerop (decf remaining)))
                             (return (values value origin t index)))))
                      (2 (when (zerop (decf remaining))
                           (multiple-value-bind (value origin) (funcall evaluate row origins presence)
                             (return (values value origin t index)))))))))))

(defun bind-window-value-argument (expression)
  "Prepare a reader without evaluating defaults or offsets ahead of demand.
Keep the general evaluator for origin tracking and non-integer expressions."
  (when expression
    (let ((bound (bind-integer-aggregate-expression expression t)))
      (lambda (row origins presence)
        (let ((*query-row-origins* origins)
              (*query-row-presence* presence))
          (cond (*datum-origin-capture* (eval-expr-with-origin expression row origins))
                (bound (values (funcall bound row) nil))
                (t (values (eval-expr expression row) nil))))))))

(defun bind-forward-window-search (cache distance scan input)
  "Advance a fixed IGNORE NULLS search one output row at a time.
The preceding search classified every row through its target. Crossing
a NULL keeps that target (evaluate it again as in nodeWindowAgg.c).
Crossing a non-NULL requires just one more match. Once exhausted, no
later row can have enough matches. Retain only the absolute position,
so replay may discard rows and the nullness map can still spill."
  (let ((target 0))
    (lambda (index item origins presence)
      (when target
        (let ((start (cond ((zerop index) 1)
                           ((= 1 (query-match-map-byte cache index)) target)
                           (t (1+ target)))))
          (multiple-value-bind (value origin found position)
              (funcall scan cache start 1 (if (zerop index) distance 1)
                       input index item origins presence nil)
            (setf target position)
            (values value origin found)))))))

(defun make-window-row-value-binder (store frame-head frame-tail in-tail-p &optional result-row)
  "Share one indexed reader across the partition's value functions.
Bind each descriptor once and evaluate its arguments only on demand.
RESULT-ROW holds dense descriptor results for the synchronous receiver
without origin capture. Its input rows can therefore be read-only."
  (multiple-value-bind (reader bookmark)
      (make-window-partition-reader store :bookmark-p t :mode :lookup)
    (let ((position (cons 0 nil)))
      (labels ((target-row (target index item origins presence)
                 (cond ((minusp target) (values nil nil))
                       ((= target index) (values item t origins nil presence))
                       (t
                        (setf (car position) target)
                        (funcall bookmark position)
                        (sql-iterator-next reader))))
               (scan-values (cache start direction remaining input index item origins presence eligible-p)
                 (scan-window-nonnull-values
                  (unless (eq cache :uncached) cache) start direction remaining
                  (lambda (target) (target-row target index item origins presence))
                  eligible-p
                  (lambda (row row-origins row-presence)
                    (funcall input (cdr row) row-origins row-presence))))
               (relative-value (kind input offset default index item origins presence cache forward)
                 (let* ((row (cdr item))
                        (distance (if offset (funcall offset row origins presence) 1)))
                   (if (eq distance +null+)
                       +null+
                       (let* ((delta (if (eq kind :lead) distance (- distance)))
                              (target (+ index delta)))
                         (when (and cache (not (zerop delta)))
                           (let ((direction (signum delta)))
                             (multiple-value-bind (value origin found)
                                 (if forward (funcall forward index item origins presence)
                                     (scan-values cache (+ index direction) direction (abs delta)
                                                  input index item origins presence nil))
                               (return-from relative-value
                                 (cond (found (values value origin))
                                       (default (funcall default row origins presence))
                                       (t +null+))))))
                         (multiple-value-bind (other present other-origins toast other-presence)
                             (target-row target index item origins presence)
                           (declare (ignore toast))
                           (cond (present (funcall input (cdr other) other-origins other-presence))
                                 (default (funcall default row origins presence))
                                 (t +null+)))))))
               (frame-value (kind input offset index item origins presence current-bookmark cache)
                 (let* ((key (car item))
                        (nth (if offset (funcall offset (cdr item) origins presence) 1))
                        (from-end (eq kind :last-value)))
                   (when (eq nth +null+) (return-from frame-value +null+))
                   (unless (plusp nth)
                     (ereport "22016" "argument of nth_value must be greater than zero"))
                   (let ((start (if from-end (1- (funcall frame-tail key))
                                    (car (funcall frame-head key current-bookmark)))))
                     (flet ((in-frame-p (target other)
                              (if from-end
                                  (>= target (car (funcall frame-head key current-bookmark)))
                                  (funcall in-tail-p (car other) target key index))))
                       (if cache
                           (scan-values cache start (if from-end -1 1) nth input index item origins presence
                                        #'in-frame-p)
                           (let ((target (+ start (1- nth))))
                             (multiple-value-bind (other present other-origins toast other-presence)
                                 (target-row target index item origins presence)
                               (declare (ignore toast))
                               (if (and present (in-frame-p target other))
                                   (funcall input (cdr other) other-origins other-presence)
                                   +null+)))))))))
        (lambda (function cache ordinal)
          (let ((kind (getf function :kind))
                (slot (if result-row ordinal (getf function :slot))))
            (destructuring-bind (input &optional offset default)
                (mapcar #'bind-window-value-argument (getf function :input))
              (let* ((back (and (typep cache 'query-match-map) (fixed-window-lookback function)))
                     (forward (and back (minusp back)
                                   (bind-forward-window-search cache (- back) #'scan-values input))))
                (lambda (item origins presence index current-bookmark)
                  (multiple-value-bind (value origin)
                      (if (member kind '(:lead :lag))
                          (relative-value kind input offset default index item origins presence cache forward)
                          (frame-value kind input offset index item origins presence current-bookmark cache))
                    (setf (aref (or result-row (cdr item)) slot) value)
                    (when origins (setf (aref origins slot) origin))))))))))))

(defun window-invalid-null-treatment-p (function)
  (and (getf function :null-treatment) (not (window-row-value-function-p function))))

(defun reject-window-null-treatment (function)
  (ereport "0A000" "function ~a does not allow RESPECT/IGNORE NULLS"
           (aggregate-window-call-name (getf function :kind))))

(defun make-window-row-projectors (store functions order peer-end frame-head frame-tail in-tail-p &optional result-row)
  "Prepare the true window functions in descriptor evaluation order."
  (let* ((value-binder (when (some #'window-row-value-function-p functions)
                         (make-window-row-value-binder store frame-head frame-tail in-tail-p result-row)))
         (ignore-count (count :ignore functions :key (lambda (function) (getf function :null-treatment))))
         (cache-budget (when (plusp ignore-count)
                         (max 1 (floor (effective-query-work-memory-bytes) ignore-count))))
         (caches nil))
    (values
     (if (or value-binder (some #'window-invalid-null-treatment-p functions))
         (loop for function in functions for ordinal from 0
               when (window-invalid-null-treatment-p function)
                 collect (let ((descriptor function))
                           (lambda (item origins presence index bookmark)
                             (declare (ignore item origins presence index bookmark))
                             (reject-window-null-treatment descriptor)))
               when (window-row-value-function-p function)
                 collect (let ((cache (when (eq (getf function :null-treatment) :ignore)
                                        (let ((value (first (getf function :input))))
                                          (if (or (analyzed-expression-volatile-p value)
                                                  (some-local-plan-expression
                                                   (lambda (expr walk)
                                                     (declare (ignore walk))
                                                     (eq (first expr) :subplan))
                                                   value))
                                              :uncached
                                              (make-query-match-map cache-budget))))))
                           (when (typep cache 'query-match-map) (push cache caches))
                           (funcall value-binder function cache ordinal))
               when (and (window-distribution-function-p function)
                         (not (window-invalid-null-treatment-p function)))
                 collect (let ((descriptor function) (project nil))
                           (lambda (item origins presence index bookmark)
                             (declare (ignore index bookmark))
                             (unless project
                               (ensure-query-replay-row store nil)
                               (setf project (make-window-distribution-projector store (list descriptor)
                                                                                 order peer-end)))
                             (funcall project item origins presence))))
         (let ((distribution (remove-if-not #'window-distribution-function-p functions)))
           (when distribution
             (let ((project (make-window-distribution-projector store distribution order peer-end)))
               (list (lambda (item origins presence index bookmark)
                       (declare (ignore index bookmark))
                       (funcall project item origins presence)))))))
     (when caches
       (lambda ()
         (dolist (cache caches)
           (let ((path (query-match-map-pathname cache)))
             (close-query-match-map cache)
             (when path (delete-query-temp-file path)))))))))

(defun make-window-frame-tail-test (rows-p whole-tail-p offset-tail)
  "Check simple frame ends from a fetched row without pulling through the whole peer group."
  (lambda (target-key target current-key current)
    (cond (offset-tail (< target (funcall offset-tail current-key)))
          (whole-tail-p t)
          ((<= target current) t)
          (rows-p nil)
          (t (window-key-equal-p target-key current-key)))))

(defun close-window-partition-resources (store close-frame close-values)
  "Release frame state and NULL caches before closing their replay store."
  (unwind-protect
       (unwind-protect
            (when close-frame (funcall close-frame))
         (when close-values (funcall close-values)))
    (when store (close-query-replay-store store))))

(defun fixed-window-lookback (function)
  "Return a constant signed distance, positive for backward searches."
  (let ((kind (getf function :kind)))
    (when (member kind '(:lag :lead))
      (let* ((offset (second (getf function :input)))
             (distance (cond ((null offset) 1)
                             ((eq (first offset) :const) (second offset)))))
        (when (integerp distance)
          (if (eq kind :lag) distance (- distance)))))))

(defun window-relative-lookback (functions)
  "Return the maximum history needed by fixed LAG and LEAD calls.
Skipping nulls can extend a backward search to the partition head.
Forward searches may read arbitrarily far ahead, but the next search
starts from the next output row. Nullness cache indexes stay absolute."
  (loop for function in functions
        for back = (fixed-window-lookback function)
        unless (and back (not (and (plusp back) (eq (getf function :null-treatment) :ignore))))
          return nil
        maximize (max 0 back)))

(defun window-can-seal-before-lookup-p (functions frame order)
  "Can the partition be read before evaluating the first window row?
A whole-tail aggregate demands every row before its first transition.
Only move the read ahead of lookups that cannot fail or have effects."
  (and (null (third frame))
       (or (eq (second frame) :unbounded-following)
           (and (null order) (eq (first frame) :range) (eq (second frame) :current)))
       (some #'window-aggregate-descriptor-p functions)
       (every (lambda (fn)
                (and (not (window-invalid-null-treatment-p fn))
                     (or (window-frame-function-p fn)
                         (and (member (getf fn :kind) '(:lead :lag :first-value :last-value))
                              (every (lambda (arg) (member (first arg) '(:col :const)))
                                     (getf fn :input))))))
              functions)))

(defun make-window-frame-partition-reader (source stage row-value-p sorted-index)
  "Keep random access for row lookups even when sealing a partition up front."
  (let ((lazy (and row-value-p
                   (not (window-can-seal-before-lookup-p
                         (getf stage :functions) (getf stage :frame) (getf stage :order))))))
    (make-window-partition-store-reader source (length (getf stage :partition))
                                        :indexed-p row-value-p :lazy-p lazy :sorted-index sorted-index
                                        :moving-functions (when (window-frame-head-moves-p (getf stage :frame))
                                                            (remove-if-not #'window-aggregate-descriptor-p (getf stage :functions))))))

(defun window-needs-peer-reader-p (store functions)
  "Relative lookups ignore the frame. Skip the peer scan when the sort
has already materialized all rows. Streaming sources retain lookahead
and its error timing."
  (or (not (query-replay-store-eof-p store))
      (some (lambda (function) (not (member (getf function :kind) '(:lead :lag)))) functions)))

(defun make-window-frame-output (store advance functions offset-p moving-head-p terminal-project)
  "Reuse the output and lookup readers only for stateless relative calls.
Every nonlocal lookup seeks explicitly. Rewind output when sliding the
sealed view. IGNORE NULLS caches, frame seekers and aggregate transitions
depend on the previous partition and require fresh readers."
  (when (and terminal-project offset-p)
    ;; Aggregate RANGE offset stages need only the keys. No output
    ;; slot is written. Both range seekers consume keys before the next pull.
    (return-from make-window-frame-output (make-window-partition-reader store)))
  (let ((mode (if terminal-project :lookup :output)))
    (if (and advance (not offset-p)
             (every (lambda (function)
                      (and (member (getf function :kind) '(:lead :lag))
                           (not (eq (getf function :null-treatment) :ignore))))
                    functions))
        (multiple-value-bind (reader seek)
            (make-window-partition-reader store :mode mode :bookmark-p t)
          (let ((start (funcall seek)))
            (values reader nil (lambda ()
                                 (when (funcall advance)
                                   (funcall seek start)
                                   t)))))
        (make-window-partition-reader store :mode mode :bookmark-p (and moving-head-p (not offset-p))))))

(defun make-window-range-seekers (store start end frame key-slot order moving-head-p)
  "Use independent cursors for moving RANGE bounds within one partition."
  (let ((direction (cdar order)))
    (values (when moving-head-p (make-window-range-bound-seeker store start key-slot direction t))
            (when (consp (second frame)) (make-window-range-bound-seeker store end key-slot direction nil)))))

(defun window-partition-size (store row-value-p)
  "Include any trimmed prefix and finish lazy lookahead before counting."
  (when (and row-value-p (not (query-replay-store-eof-p store)))
    (ensure-query-replay-row store nil))
  (+ (query-replay-store-first-index store)
     (query-row-spool-count (query-replay-store-spool store))))

(defun make-window-buffered-frame-iterator (source stage aggregates sorted-index terminal-project)
  "Evaluate a buffered frame, with ordinary window functions preceding aggregate transitions."
  (let* ((functions (getf stage :functions))
         (row-value-p (some #'window-row-value-function-p functions))
         (frame-functions (remove-if-not #'window-frame-function-p functions))
         (width (getf stage :width))
         (result-row (when (and terminal-project row-value-p) (make-array (length functions))))
         (key-slot (length (getf stage :partition)))
         (order (getf stage :order))
         (frame (getf stage :frame))
         (offset-p (and (or aggregates row-value-p) (eq (first frame) :range-offset)))
         (rows-p (eq (first frame) :rows))
         (moving-head-p (and (not result-row) (window-frame-head-moves-p frame)))
         (whole-tail-p (eq (second frame) :unbounded-following))
         (rank (when (some #'window-ranking-function-p frame-functions)
                 (make-window-transition)))
         (lookback (and row-value-p (not offset-p) (not (and aggregates moving-head-p))
                        (window-relative-lookback (remove-if #'window-frame-function-p functions))))
         (next-partition (make-window-frame-partition-reader source stage row-value-p sorted-index))
         (first-position (cons 0 nil))
         (advance nil) (initialized-p nil) (start nil) (end nil)
         (store nil) (output nil) (output-bookmark nil) (partition-key nil)
         (position 0) (peer-key nil) (peer-head nil)
         (head nil) (tail nil) (peer-end nil) (projectors nil) (close-projectors nil)
         (aggregate nil) (close-aggregate nil)
         (prior-head nil) (prior-tail nil) (cached-results nil) (cached-origins nil))
    (labels ((close-partition ()
               (let ((old-store store) (close-frame close-aggregate) (close-values close-projectors))
                 (setf advance nil store nil output nil output-bookmark nil head nil tail nil peer-end nil
                       projectors nil close-projectors nil aggregate nil close-aggregate nil
                       peer-key nil peer-head nil prior-head nil prior-tail nil
                       cached-results nil cached-origins nil)
                 (close-window-partition-resources old-store close-frame close-values)))
             (open-partition ()
               (let (slide)
                 (sb-sys:without-interrupts
                   (multiple-value-setq (store partition-key slide)
                     (sb-sys:allow-with-interrupts (funcall next-partition))))
                 (when store
                   (multiple-value-setq (output output-bookmark advance)
                     (make-window-frame-output store slide functions offset-p moving-head-p terminal-project))
                   (setf position 0
                         peer-end (when (and (or aggregates row-value-p) (not rows-p) (eq (second frame) :current) order
                                             (window-needs-peer-reader-p store functions))
                                    (make-window-peer-end-seeker store)))
                   (when offset-p
                     (multiple-value-setq (head tail)
                       (make-window-range-seekers store start end frame key-slot order moving-head-p)))
                   (multiple-value-setq (projectors close-projectors)
                     (make-window-row-projectors store functions order peer-end #'frame-head #'frame-tail
                                                 (make-window-frame-tail-test rows-p whole-tail-p
                                                                              (when tail #'frame-tail)) result-row))
                   (when aggregates
                     (multiple-value-setq (aggregate close-aggregate)
                       (make-window-frame-aggregator store aggregates moving-head-p)))
                   t)))
             (frame-head (key bookmark)
               (cond (head (funcall head (aref key key-slot)))
                     ((not moving-head-p) first-position)
                     (rows-p bookmark)
                     (t
                      (unless (and peer-key (window-key-equal-p key peer-key))
                        (setf peer-key key peer-head bookmark))
                      peer-head)))
             (frame-tail (key)
               (cond (tail (car (funcall tail (aref key key-slot))))
                     (whole-tail-p (window-partition-size store row-value-p))
                     (rows-p position)
                     (peer-end (funcall peer-end key))
                     (t (window-partition-size store row-value-p))))
             (aggregate-frame (start end)
               (unless (and (eql prior-head (car start)) (eql prior-tail end))
                 (multiple-value-setq (cached-results cached-origins) (funcall aggregate start end))
                 (setf prior-head (car start) prior-tail end))
               (values cached-results cached-origins))
             (project (item origins presence bookmark)
               (incf position)
               (dolist (projector projectors)
                 (funcall projector item origins presence (1- position) bookmark))
               (let ((key (car item)))
                 (multiple-value-bind (row-position row-rank dense)
                     (when rank (advance-window-transition rank nil (cdr item) partition-key key))
                   (multiple-value-bind (results aggregate-origins)
                       (if aggregate
                           (aggregate-frame (frame-head key bookmark) (frame-tail key))
                           (progn
                             (when (or head (and moving-head-p (not rows-p)))
                               (frame-head key bookmark))
                             (when (or tail peer-end) (frame-tail key))
                             (values nil nil)))
                     ;; Peer and prefix readers have consumed the current row.
                     (when lookback
                       (trim-indexed-replay-prefix store (- position lookback)))
                     (when (and result-row frame-functions)
                       (window-project-row result-row frame-functions results row-position row-rank dense))
                     (if terminal-project
                         (funcall terminal-project (or result-row results) (cdr item))
                         (values (window-project-row (cdr item) frame-functions results row-position row-rank dense)
                                 t (window-output-origins origins width frame-functions aggregate-origins)
                                 nil presence)))))))
      (make-sql-iterator
       (lambda ()
         (unless initialized-p
           (when offset-p
             (let ((type (expr-type (caar order))))
               (setf start (prepare-window-range-bound (third frame) type "starting")
                     end (prepare-window-range-bound (second frame) type "ending"))))
           (setf initialized-p t))
         (loop
           (unless (or output (open-partition)) (return (values nil nil)))
           (let ((bookmark (when output-bookmark (funcall output-bookmark))))
             (multiple-value-bind (item present origins toast presence) (sql-iterator-next output)
               (declare (ignore toast))
               (when present (return (project item origins presence bookmark)))))
           (if (and advance (funcall advance)) (setf position 0) (close-partition))))
       (lambda ()
         (unwind-protect (close-partition) (close-sql-iterator source)))))))

(defun make-window-ntile-projector (function total)
  "Fill one NTILE slot, fixing its bucket count at the first non-NULL input."
  (let ((input (getf function :input))
        (slot (getf function :slot))
        (bucket 0) (rows-in-bucket 0) (bucket-size 0) (larger-buckets 0))
    (lambda (row)
      (setf (aref row slot)
            (block bucket-value
              (when (zerop bucket)
                (let ((count (eval-expr input row)))
                  (when (eq count +null+) (return-from bucket-value +null+))
                  (unless (plusp count)
                    (ereport "22014" "argument of ntile must be greater than zero"))
                  (multiple-value-bind (size remainder) (floor total count)
                    (setf bucket 1
                          larger-buckets (if (plusp size) remainder 0)
                          bucket-size (max 1 (if (plusp larger-buckets) (1+ size) size))))))
              (when (> (incf rows-in-bucket) bucket-size)
                (when (= bucket larger-buckets) (decf bucket-size))
                (incf bucket)
                (setf rows-in-bucket 1))
              bucket)))))

(defun make-window-peer-end-seeker (store)
  "Return the exclusive peer end row index for each successive output key."
  ;; An unsealed partition can retain mutable row values as it grows.
  ;; Compare only its private keys, without detaching the payload.
  (let ((reader (if (query-row-spool-sealed-p (query-replay-store-spool store))
                    (make-window-partition-reader store)
                    (make-query-replay-reader store :row-mode :read-only :values-only-p t)))
        (position 0) (key nil) (initialized-p nil))
    (labels ((advance ()
               (multiple-value-bind (row present) (sql-iterator-next reader)
                 (setf key (when present (car row))))))
      (lambda (current)
        (unless initialized-p
          (advance)
          (setf initialized-p t))
        (loop while (and key (window-key-equal-p current key))
              do (incf position) (advance))
        position))))

(defun make-window-distribution-projector (store functions order &optional seek-peer-end)
  "Fill the distribution slots on owned output rows from this sealed partition."
  (let* ((total (query-row-spool-count (query-replay-store-spool store)))
         (bucket-projectors (loop for f in functions when (eq (getf f :kind) :ntile)
                                  collect (make-window-ntile-projector f total)))
         (peer-functions (remove :ntile functions :key (lambda (f) (getf f :kind))))
         (seek-peers (or seek-peer-end
                         (when (and order (find :cume-dist peer-functions :key (lambda (f) (getf f :kind))))
                           (make-window-peer-end-seeker store))))
         (position 0) (peer-start 0) (peer-end total) (peer-key nil))
    (lambda (item origins presence)
      (incf position)
      (when (and peer-functions (not (and peer-key (window-key-equal-p peer-key (car item)))))
        (setf peer-key (car item) peer-start position)
        (when seek-peers (setf peer-end (funcall seek-peers peer-key))))
      (let ((row (cdr item)))
        (when bucket-projectors
          (let ((*query-row-origins* origins)
                (*query-row-presence* presence))
            (dolist (projector bucket-projectors) (funcall projector row))))
        (dolist (function peer-functions row)
          (setf (aref row (getf function :slot))
                (ecase (getf function :kind)
                  (:percent-rank
                   (if (= total 1) 0d0
                       (/ (float (1- peer-start) 1d0) (float (1- total) 1d0))))
                  (:cume-dist (/ (float peer-end 1d0) (float total 1d0))))))))))

(defun make-window-distribution-iterator (source stage)
  "Read one spillable partition at a time for windows that require its row count."
  (let ((next-partition (make-window-partition-store-reader source (length (getf stage :partition))))
        (store nil) (output nil) (project nil))
    (labels ((close-partition ()
               (when store (close-query-replay-store store))
               (setf store nil output nil project nil))
             (open-partition ()
               (sb-sys:without-interrupts
                 (setf store (sb-sys:allow-with-interrupts (funcall next-partition))))
               (when store
                 (setf output (make-query-replay-reader store)
                       project (make-window-distribution-projector store (getf stage :functions)
                                                                   (getf stage :order)))
                 t)))
      (make-sql-iterator
       (lambda ()
         (loop
           (unless (or output (open-partition)) (return (values nil nil)))
           (multiple-value-bind (item present origins toast presence) (sql-iterator-next output)
             (declare (ignore toast))
             (when present
               (return (values (funcall project item origins presence) t origins nil presence))))
           (close-partition)))
       (lambda ()
         (unwind-protect (close-partition) (close-sql-iterator source)))))))

(defun make-window-incremental-sort (input order prefix)
  "Sort one equal prefix at a time, retaining one lookahead from the next group.
An earlier window stage owns private rows. Keep their full decorated keys
so the ordinary compact window sort and peer comparisons can use them."
  (let (pending origins presence exhausted reader)
    (labels ((advance ()
               (multiple-value-bind (row present row-origins toast row-presence) (sql-iterator-next input)
                 (declare (ignore toast))
                 (setf pending row origins row-origins presence row-presence exhausted (not present))))
             (same-group-p (key)
               (and pending (window-key-prefix-equal-p key (car pending) prefix)))
             (next-group ()
               (let* ((first pending) (key (car first)) (first-origins origins)
                                      (first-presence (copy-query-sort-value presence)))
                 (advance)
                 (unless (same-group-p key)
                   (return-from next-group (values first t first-origins nil first-presence)))
                 (setf reader
                       (make-select-sort-iterator
                        (make-sql-iterator
                         (lambda ()
                           (cond (first (values (shiftf first nil) t first-origins nil first-presence))
                                 ((same-group-p key)
                                  (multiple-value-prog1
                                      (values pending t origins nil (copy-query-sort-value presence))
                                    (advance))))))
                        order :window-p t))
                 (values nil nil)))
             (pull ()
               (loop
                 (when reader
                   (multiple-value-bind (row present row-origins toast row-presence) (sql-iterator-next reader)
                     (when present (return (values row t row-origins toast row-presence))))
                   (close-sql-iterator (shiftf reader nil)))
                 (unless (or pending exhausted) (advance))
                 (unless pending (return (values nil nil)))
                 (multiple-value-bind (row present row-origins toast row-presence) (next-group)
                   (when present (return (values row t row-origins toast row-presence)))))))
      (make-sql-iterator #'pull
                         (lambda ()
                           (unwind-protect (close-sql-iterator reader)
                             (close-sql-iterator input)))))))

(defun make-window-stage-source (input stage &optional resident-run-consumer sorted-index borrow-p scalar-range-p)
  "Decorate input rows with private output slots before sorting the stage."
  (let* ((order (window-stage-order stage))
         (keys (mapcar #'car order))
         (private-p (getf stage :private-input-p))
         ;; A terminal RANGE reader only borrows its key until the next pull.
         (scalar-key (and scalar-range-p sorted-index private-p (null (getf stage :partition))
                          (window-stage-needs-sort-p stage t) (null (getf stage :presorted-prefix))
                          (= (length keys) 1) (eq (caar keys) :col)
                          (member (expr-type (car keys)) '(:int2 :int4 :int8))
                          (car keys)))
         (width (getf stage :width))
         (projection (getf stage :input-projection))
         ;; Most stages sort by one or two precomputed column slots.
         (slot1 (and keys (eq (caar keys) :col) (1- (second (car keys)))))
         (slot2 (and (cdr keys) (eq (caadr keys) :col) (1- (second (cadr keys)))))
         (decorated (make-mapping-sql-iterator
                     input
                     (lambda (row)
                       (let ((origins *query-row-origins*))
                         (cond (projection
                                (multiple-value-setq (row origins)
                                  (window-input-with-origins row projection origins width)))
                               ((not private-p)
                                (setf origins (window-pad-origins origins width))))
                         (let ((padded (if private-p row
                                           (replace (make-array width :initial-element +null+) row))))
                           (values (cons (cond (scalar-key (eval-expr scalar-key row))
                                               ((and slot1 (null (cdr keys))) (vector (aref row slot1)))
                                               ((and slot1 slot2 (null (cddr keys))) (vector (aref row slot1) (aref row slot2)))
                                               (keys (map 'vector (lambda (key) (eval-expr key row)) keys))
                                               (t #())) padded) t origins)))))))
    (if (and keys (window-stage-needs-sort-p stage t))
        (let ((sort-order (loop for entry in order for position from 1
                                collect (cons (list :sort-output position) (cdr entry))))
              (prefix (getf stage :presorted-prefix)))
          ;; Input spills must outlive each group's temporary file owner.
          ;; Resident indexes cover a whole stage. Group readers only stream.
          (if (and prefix *query-temp-cleanup-owner*)
              (make-window-incremental-sort decorated sort-order prefix)
              (make-select-sort-iterator
               decorated sort-order
               :indexed-window-p (not (null sorted-index))
               :resident-run-consumer (or resident-run-consumer
                                          (when sorted-index
                                            (lambda (run) (setf (car sorted-index) run))))
               :window-p (if borrow-p :borrow t))))
        decorated)))

(defun make-window-group-reader (store)
  "Seal a peer or partition buffer and consume it exactly once.
The ordinary replay reader copies resident rows for independent scans.
Here the sole reader takes the private rows so projection can fill their
aggregate slots. Keep the general reader for spill and origin decoding."
  (let ((spool (query-replay-store-spool store)))
    (query-row-spool-seal spool)
    (setf (query-replay-store-eof-p store) t)
    (unless (and (null (query-replay-store-readers store))
                 (null (query-row-spool-pathname spool))
                 (replay-presence-pair-p store))
      (return-from make-window-group-reader (make-query-replay-reader store)))
    (let ((rows (query-replay-store-memory-rows store))
          (index 0))
      (when (query-replay-store-closed-p store)
        (error "Cannot consume a closed window group"))
      (close-query-replay-store store)
      (make-sql-iterator
       (lambda ()
         (when (< index (length rows))
           (let ((item (shiftf (aref rows index) nil)))
             (incf index)
             (values (car item) t nil nil (cdr item)))))
       (lambda () (setf rows nil))))))

(defun take-window-sort-row (item)
  "Consume a decorated row once the group transition has passed it.
The padded vector is private, but mutable slots and presence can still
belong to the stage input and must be detached for the consumer."
  (let ((row (cdr (query-sort-item-row item))))
    (values (if (scalar-replay-row-p row) row (copy-query-sort-value row))
            t nil nil (copy-query-sort-value (query-sort-item-with-metadata-presence item)))))

(defun window-singleton-row (row presence)
  "Keep a private scalar row until lookahead finds another peer.
Charge the same compact entry as a replay store, including the index
allowance. Presence can change on the next pull."
  (when (and (not *datum-origin-capture*) (scalar-replay-row-p row))
    (let ((item (cons row presence)))
      (when (<= (+ +replay-index-entry-bytes+ (compact-query-row-charge item nil))
                (effective-query-work-memory-bytes))
        (setf (cdr item) (copy-query-sort-value presence))
        item))))

(defun compact-window-singletons-p (index prefix)
  "Check adjacent integer keys before unpacking rows. NIL compares the
complete sort key for RANGE peers. Whole partitions use only their PREFIX
columns, with zero meaning one group for the entire input."
  (let* ((indices (compact-sort-index-indices index))
         (run (compact-sort-index-run index))
         (leading (compact-sort-run-leading run))
         (trailing (and (or (null prefix) (= prefix 2)) (compact-sort-run-trailing run))))
    (declare (type (simple-array (unsigned-byte 32) (*)) indices)
             (type (simple-array (signed-byte 32) (*)) leading)
             (type (or null (simple-array (signed-byte 32) (*))) trailing)
             (optimize (speed 3)))
    (when (eql prefix 0) (return-from compact-window-singletons-p nil))
    (loop for i from 1 below (length indices)
          for left = (aref indices (1- i))
          for right = (aref indices i)
          when (zerop (mod i +radix-sort-chunk-positions+)) do (check-for-interrupts)
            never (and (= (aref leading left) (aref leading right))
                       (or (null trailing) (= (aref trailing left) (aref trailing right)))))))

(defun make-window-group-source (input stage invalid-null-treatment consume-run)
  "Delay unsupported NULL treatment errors until the stage produces a row."
  (let ((source (make-window-stage-source input stage consume-run)))
    (if invalid-null-treatment
        (make-mapping-sql-iterator
         source (lambda (item)
                  (declare (ignore item))
                  (reject-window-null-treatment invalid-null-treatment)))
        source)))

(defun window-resident-singleton-p (items key prefix)
  "At group start the resident cursor still points at the current item.
Only its immediate successor can extend the group. A whole partition
compares the partition prefix, including the empty prefix."
  (let ((next (second items)))
    (or (null next)
        (not (window-key-prefix-equal-p key (car (query-sort-item-row next))
                                        (or prefix (length key)))))))

(defun window-group-needs-peers-p (restart-frame rankings)
  "ROW_NUMBER needs only position. The group reader already identifies
RANGE peers unless a frame restart or ranking also needs the peer key."
  (or (eq restart-frame :range)
      (some (lambda (f) (member (getf f :kind) '(:rank :dense-rank))) rankings)))

(defun close-window-group-transition (transition)
  (close-aggregate-transition-states (window-transition-states transition))
  (setf (window-transition-states transition) nil
        (window-transition-scalar-results transition) nil
        (window-transition-partition-key transition) nil
        (window-transition-peer-key transition) nil
        (window-transition-origins transition) nil
        (window-transition-read-inputs transition) nil))

(defun make-window-group-iterator (input stage functions aggregates invalid-null-treatment &optional terminal-project)
  ;; ROWS prefixes can be returned immediately. RANGE peers and whole
  ;; partitions must be accumulated before their rows can share a result;
  ;; PENDING holds the first row of the next group across iterator calls.
  (let* ((partition (getf stage :partition))
         (resident nil) (remaining 0)
         (rankings (remove-if #'window-aggregate-descriptor-p functions))
         (whole-p (and aggregates (eq (second (getf stage :frame)) :unbounded-following)))
         (prefix (when whole-p (length partition)))
         (buffered-p (or whole-p (and aggregates (eq (first (getf stage :frame)) :range))))
         (restart-frame (when (and aggregates (eq (third (getf stage :frame)) :current))
                          (first (getf stage :frame))))
         (track-peers (window-group-needs-peers-p restart-frame rankings))
         (transition (make-window-transition)) (results-origins nil) (pending nil)
         (single nil) (buffer nil) (reader nil) (results nil)
         (source (make-window-group-source
                  input stage invalid-null-treatment
                  (when (and buffered-p (not terminal-project) (not *datum-origin-capture*))
                    (lambda (run)
                      (if (compact-sort-index-p run)
                          (when (compact-window-singletons-p run prefix)
                            (setf buffered-p nil))
                          (setf resident run)))))))
    (setf (window-transition-read-inputs transition) (bind-window-aggregate-inputs aggregates))
    (bind-scalar-window-group transition aggregates)
    (labels
        ((close-buffer ()
           (when reader (close-sql-iterator reader) (setf reader nil))
           (when buffer (close-query-replay-store buffer) (setf buffer nil))
           (when (and results (window-transition-scalar-results transition))
             (fill results nil))
           (setf results nil results-origins nil single nil))
         (take-item ()
           (if pending
               (let ((saved (prog1 pending (setf pending nil))))
                 (values (first saved) t (second saved) nil (third saved)))
               (sql-iterator-next source)))
         (row-partition (item) (if partition (subseq (car item) 0 (length partition)) #()))
         (row-peer (item)
           (when track-peers
             (if partition (subseq (car item) (length partition)) (car item))))
         (advance (item origins presence &optional same-group-p)
           (let ((*query-row-origins* origins)
                 (*query-row-presence* presence))
             ;; Only the first row can reset a buffered group. Without
             ;; ranking functions later rows need just the aggregate step.
             (if (and same-group-p (null rankings))
                 (step-window-aggregates transition aggregates (cdr item))
                 (advance-window-transition transition aggregates (cdr item)
                                            (row-partition item) (row-peer item) restart-frame))))
         (advance-group-row (item origins presence same-group-p)
           (multiple-value-bind (position rank dense) (advance item origins presence same-group-p)
             ;; Retain only the padded row, with ranks already in place.
             (let ((row (cdr item)))
               (when rankings (window-project-row row rankings nil position rank dense))
               (cond
                 ((or resident terminal-project) (incf remaining))
                 ((and (not same-group-p) (setf single (window-singleton-row row presence))))
                 (t
                  (unless buffer
                    (setf buffer (make-query-replay-store nil (effective-query-work-memory-bytes) nil t))
                    (when single
                      (append-query-replay-row buffer (car single) nil (cdr single) t)
                      (setf single nil)))
                  (append-query-replay-row buffer row origins presence (scalar-replay-row-p row)))))))
         (next-output ()
           ;; The sort cursor can be one item ahead in PENDING. Consume exactly
           ;; the rows advanced for this group, leaving that item for the next.
           (cond (single (let ((item (shiftf single nil))) (values (car item) t nil nil (cdr item))))
                 (reader (sql-iterator-next reader))
                 ((plusp remaining) (decf remaining) (take-window-sort-row (pop resident))))))
      (make-sql-iterator
       (lambda ()
         (loop
           (when results
             (when (and terminal-project (plusp remaining))
               (decf remaining)
               (return (funcall terminal-project results nil)))
             (multiple-value-bind (row present origins toast presence) (next-output)
               (declare (ignore toast))
               (when present (return (values (window-project-row row aggregates results nil nil nil) t
                                             (window-output-origins origins (getf stage :width) functions results-origins)
                                             nil presence))))
             (close-buffer))
           (multiple-value-bind (first present origins toast presence) (take-item)
             (declare (ignore toast))
             (unless present (return (values nil nil)))
             (when (or (not buffered-p)
                       (and resident (window-resident-singleton-p resident (car first) prefix)))
               (multiple-value-bind (position rank dense) (advance first origins presence)
                 (multiple-value-bind (row ok metadata saved mask)
                     (if resident (take-window-sort-row (pop resident)) (values (cdr first) t nil nil presence))
                   (declare (ignore ok metadata saved))
                   (return (values (window-project-row row functions (window-group-results transition aggregates)
                                                       position rank dense) t
                                   (window-output-origins origins (getf stage :width) functions (window-transition-origins transition))
                                   nil mask)))))
             (let* ((group-key (car first))
                    (key-count (or prefix (length group-key))))
               (advance-group-row first origins presence nil)
               (loop
                 (multiple-value-bind (item present item-origins toast item-presence) (sql-iterator-next source)
                   (declare (ignore toast))
                   (unless present (return))
                   (unless (window-key-prefix-equal-p group-key (car item) key-count)
                     (setf pending (list item item-origins item-presence))
                     (return))
                   (advance-group-row item item-origins item-presence t))))
             (when buffer (setf reader (make-window-group-reader buffer)))
             (setf results (window-group-results transition aggregates)
                   results-origins (let ((origins (window-transition-origins transition)))
                                     (and origins (copy-seq origins)))))))
       (lambda ()
         (close-buffer)
         (close-window-group-transition transition)
         (close-sql-iterator source)
         (setf resident nil pending nil))))))

(defun terminal-window-result-indices (node &optional sorted-p)
  "Map bare targets to results. Negative indices identify one-based scan
columns copied into a final sort before the RANGE reader advances.
Without ORDER BY all rows are peers in RANGE mode. ROWS prefixes still
depend on the current position. Only a terminal receiver can discard
the original rows and their presence metadata."
  (when (and (eq (first node) :project) (eq (first (third node)) :window)
             (not (fourth node)) (not *query-sort-project*)
             (not *query-plan-instrumentation-p*) (not *datum-origin-capture*))
    (let* ((stage (second (third node)))
           (functions (getf stage :functions))
           (width (when (and sorted-p functions)
                    (reduce #'min functions :key (lambda (fn) (getf fn :slot)))))
           (frame (getf stage :frame))
           (mode (cond ((and (not sorted-p) (getf stage :order) (equal frame '(:range :current))
                             (every #'window-aggregate-descriptor-p functions))
                        :peer-aggregate)
                       ((eq (first frame) :range-offset)
                        (when (every #'window-aggregate-descriptor-p functions) :range))
                       ((and (getf stage :order)
                             (every (lambda (fn) (member (getf fn :kind) '(:lead :lag))) functions)
                             ;; Preserve bounded history for fixed backward offsets.
                             (some (lambda (fn) (not (plusp (or (fixed-window-lookback fn) 0)))) functions))
                        :relative)
                       ;; The result vector has no moving-head bookmark.
                       ((and sorted-p (getf stage :order) (equal frame '(:range :current))
                             (some #'window-row-value-function-p functions)
                             (notany #'window-distribution-function-p functions)
                             (some (lambda (fn) (not (member (getf fn :kind) '(:lead :lag)))) functions))
                        :range-prefix))))
      (when (and (or mode
                     (and (null (getf stage :partition)) (null (getf stage :order))
                          (null (third frame))
                          (or (eq (second frame) :unbounded-following)
                              (and (eq (first frame) :range) (eq (second frame) :current)))))
                 (notany #'window-invalid-null-treatment-p functions))
        (values (loop for target in (second node)
                      for expr = (getf target :expr)
                      for index = (and (eq (first expr) :col)
                                       (position (1- (second expr)) functions
                                                 :key (lambda (descriptor) (getf descriptor :slot))))
                      for source = (and width (eq mode :range) (not index)
                                        (eq (first expr) :col) (<= 1 (second expr) width)
                                        (member (expr-type expr) '(:int2 :int4 :int8))
                                        (window-input-expression expr))
                      if index collect index
                        else if (eq (first source) :col) collect (- (second source))
                               else return nil) mode width)))))

(defun reduce-terminal-window (input aggregates indices)
  "Return the common target values and the number of rows sharing them.
Without partition or order keys, transition arguments consume the input
directly. The ordinary group iterator also needs padded rows for replay."
  (let ((transition (make-window-transition :read-inputs (bind-window-aggregate-inputs aggregates)))
        (count 0))
    (unwind-protect
         (progn
           (map-sql-iterator
            input (lambda (row)
                    (when (zerop count)
                      (setf (window-transition-states transition)
                            (make-aggregate-transition-states aggregates)))
                    (step-window-aggregates transition aggregates row)
                    (incf count)))
           (values (when (plusp count)
                     (let ((results (aggregate-transition-results (window-transition-states transition) aggregates nil)))
                       (map 'vector (lambda (index) (aref results index)) indices)))
                   count))
      (close-aggregate-transition-states (window-transition-states transition)))))

(defun make-buffered-window-stage (input stage aggregates &optional terminal-project)
  "Route resident sorts to partition readers unless datum origins need replay."
  (let* ((index (unless *datum-origin-capture* (cons nil 0)))
         (source (make-window-stage-source input stage nil index nil
                                           (and terminal-project aggregates
                                                (eq (first (getf stage :frame)) :range-offset)))))
    (make-window-buffered-frame-iterator source stage aggregates index terminal-project)))

(defun terminal-window-input (input stage &optional final-order)
  "Keep owned scan rows when a terminal window can discard its extra slots.
Under a final sort the stage decorator may also compute keys,
provided it evaluates each exactly once in analysis order. Arguments and
the final sort may reuse plain columns but never recompute a key."
  (labels ((fallback () (return-from terminal-window-input (values input stage final-order)))
           (column-p (key) (eq (first key) :col))
           (restore (expr)
             (cond ((atom expr) expr)
                   ((column-p expr)
                    (let ((key (window-input-expression expr)))
                      (unless (column-p key) (fallback))
                      key))
                   ((member (first expr) '(:subplan :outer-ref :sort-output)) expr)
                   (t (map-local-expression-operands #'restore expr))))
           (restore-order (order function)
             (mapcar (lambda (item) (cons (funcall function (car item)) (cdr item))) order))
           (restore-function (descriptor)
             (let ((copy (copy-list descriptor)))
               ;; With a final sort the stage decorator owns key evaluation.
               (map-window-row-expressions #'restore copy :keys-p (null final-order))
               copy)))
    (unless (and (eq (first input) :window-input)
                 (getf stage :private-input-p)
                 (eq (first (third input)) :seq-scan))
      (fallback))
    (let ((copy (copy-list stage))
          (computed (remove-if #'column-p (second input))))
      (when (and computed (null final-order)) (fallback))
      (setf (getf copy :partition) (mapcar #'window-input-expression (getf stage :partition))
            (getf copy :order) (restore-order (getf stage :order) #'window-input-expression)
            (getf copy :functions) (mapcar #'restore-function (getf stage :functions)))
      (unless (equal computed (remove-if #'column-p (mapcar #'car (window-stage-order copy))))
        (fallback))
      (values (third input) copy (restore-order final-order #'restore)))))

(defun make-sorted-window-input (node relations order)
  "Feed a projected-only sort from buffered results and borrowed source columns.
The ordinary projector copies the entire window row to fill its output slots.
Here the sort keeps only a fresh target vector and extracts keys before
the next pull. Return the corresponding sort order as a second value
when column positions change. The first zero-based result slot bounds
the one-based input column numbers. Reject keys needing unwritten slots."
  (multiple-value-bind (indices mode width) (terminal-window-result-indices node t)
    (when (and indices (member mode '(:relative :range :range-prefix)))
      (let* ((window (third node))
             (stage (second window))
             (pair (cons nil nil)))
        (when (loop for (key) in order
                    always (case (first key)
                             (:sort-output t)
                             (:col (and (not (eq mode :range)) (<= 1 (second key) width)))))
          (multiple-value-bind (input stage keys) (terminal-window-input (third window) stage order)
            (when (or (eq mode :relative) (not (eq input (third window))))
              ;; The restored descriptors are private. Value readers write
              ;; by ordinal, so give ranking and aggregate targets the same layout.
              (when (eq mode :range-prefix)
                (loop for fn in (getf stage :functions) for ordinal from 0
                      do (setf (getf fn :slot) ordinal)))
              (values
               (make-buffered-window-stage
                (make-physical-plan-iterator input relations) stage
                (case mode
                  (:range (getf stage :functions))
                  (:range-prefix (remove-if-not #'window-aggregate-descriptor-p (getf stage :functions))))
                (if (some #'minusp indices)
                    (lambda (results row)
                      (flet ((target (index)
                               (if (minusp index) (aref row (1- (- index))) (svref results index))))
                        (setf (car pair) (map 'vector #'target indices)
                              (cdr pair) row)
                        (values pair t)))
                    (lambda (results row)
                      (setf (car pair) (map 'vector (lambda (index) (svref results index)) indices)
                            (cdr pair) row)
                      (values pair t))))
               keys))))))))

(defun bind-forward-window-value (expression)
  "Repeated IGNORE NULLS targets must give the same result on each visit.
The integer binder admits only replayable expressions. NULLIF has no
bound evaluator, so use its ordinary semantics with the same operand guard."
  (or (bind-integer-aggregate-expression expression t)
      (when (and (eq (first expression) :nullif)
                 (bind-integer-aggregate-expression (second expression) t)
                 (bind-integer-aggregate-expression (third expression) t))
        (lambda (row) (eval-expr expression row)))))

(defun make-forward-window-iterator (source key-count distance read-value default results output)
  "Emit the Dth following non-NULL value until its oldest contributing
position becomes current. A ring of D positions replaces row replay,
including across arbitrarily long NULL gaps. The first partition row
is never a target. Its expression must not run."
  (let ((positions (make-array distance :initial-element nil))
        (next 0) (filled 0) (rows-seen 0) (output-end 0) (remaining 0)
        (partition nil) (done nil))
    (labels ((finish-partition ()
               (when (plusp rows-seen)
                 (setf remaining (- rows-seen output-end))
                 (fill results default)))
             (accept (value)
               (setf (svref positions next) rows-seen)
               (when (= (incf next) distance) (setf next 0))
               (when (< filled distance) (incf filled))
               (when (= filled distance)
                 (let ((end (svref positions next)))
                   (setf remaining (- end output-end) output-end end)
                   (fill results value))))
             (advance ()
               (multiple-value-bind (item present) (sql-iterator-next source)
                 (cond ((not present)
                        (finish-partition)
                        (setf done t))
                       ((or (zerop rows-seen)
                            (and (plusp key-count)
                                 (not (window-key-prefix-equal-p partition (car item) key-count))))
                        (finish-partition)
                        (when (plusp key-count) (setf partition (subseq (car item) 0 key-count)))
                        (setf rows-seen 1 output-end 0 next 0 filled 0))
                       (t
                        (let ((value (funcall read-value (cdr item))))
                          (unless (eq value +null+) (accept value)))
                        (incf rows-seen))))))
      (make-sql-iterator
       (lambda ()
         (loop while (and (zerop remaining) (not done)) do (advance))
         (when (plusp remaining)
           (decf remaining)
           (values output t)))
       (lambda () (close-sql-iterator source))))))

(defun try-forward-window-iterator (input stage results output)
  "Stream one terminal integer IGNORE NULLS lookup after a required sort.
Defaults needing a source row and dynamic offsets require ordinary replay."
  (let* ((functions (getf stage :functions))
         (fn (first functions))
         (back (fixed-window-lookback fn))
         (args (getf fn :input))
         (default (third args)))
    (when (and (null (rest functions)) (getf stage :sort-required)
               (eq (getf fn :null-treatment) :ignore)
               (or (null default) (eq (first default) :const))
               back (< (- array-dimension-limit) back 0)
               (<= (+ 128 (* -8 back)) (effective-query-work-memory-bytes)))
      (let ((read-value (bind-forward-window-value (first args))))
        (when read-value
          (make-forward-window-iterator
           (make-window-stage-source input stage nil nil t) (length (getf stage :partition))
           (- back) read-value (if default (second default) +null+) results output))))))

(defun make-terminal-window-iterator (node relations values-only-p)
  "Project bare window results for the synchronous wire encoder.
The receiver borrows the result and never needs the source environment."
  (multiple-value-bind (indices mode) (terminal-window-result-indices node)
    (unless indices (return-from make-terminal-window-iterator nil))
    (let* ((window (third node))
           (stage (second window))
           (functions (getf stage :functions))
           (reducer (unless mode
                      (if (every #'window-aggregate-descriptor-p functions)
                          (lambda (input) (reduce-terminal-window input functions indices))
                          (bind-terminal-window-values functions indices)))))
      (when mode
        (let* ((values (make-array (length indices)))
               (output (if values-only-p values (cons values nil)))
               (project (lambda (results row)
                          (declare (ignore row))
                          (loop for index in indices for slot from 0
                                do (setf (svref values slot) (aref results index)))
                          (values output t))))
          ;; Every peer has the same targets. Keep the count in place of
          ;; replaying padded input rows for the synchronous receiver.
          (when (eq mode :peer-aggregate)
            (return-from make-terminal-window-iterator
              (make-window-group-iterator (make-physical-plan-iterator (third window) relations)
                                          stage functions functions nil project)))
          (multiple-value-bind (input stage) (terminal-window-input (third window) stage)
            (let ((source (make-physical-plan-iterator input relations)))
              (return-from make-terminal-window-iterator
                (or (and (eq mode :relative) (try-forward-window-iterator source stage values output))
                    (make-buffered-window-stage source stage (when (eq mode :range) (getf stage :functions)) project)))))))
      (when reducer
        (let* ((input (make-physical-plan-iterator (third window) relations))
               (remaining nil)
               (output nil))
          (make-sql-iterator
           (lambda ()
             (unless remaining
               (multiple-value-bind (row count) (funcall reducer input)
                 (close-sql-iterator input)
                 (setf remaining count output (if values-only-p row (cons row nil)))))
             (when (plusp remaining)
               (decf remaining)
               (values output t)))
           (lambda () (close-sql-iterator input))))))))

(defun window-history-value-bytes (column)
  "Bound a saved column including its vector slot and any detached value.
The generic spill estimate needs an actual value. Here the decision
must precede the first pull, so use the declared character limit."
  (case (expr-type column)
    ((:bool :int2 :int4) 8)
    ((:int8 :float4 :float8 :uuid) 64)
    (:varchar
     (let ((limit (sql-varchar-typmod-length (or (expr-typmod column) -1))))
       (when limit (+ 40 (* 4 limit)))))))

(defun bind-terminal-window-endpoint (function results index budget)
  "Retain only a selected column value. A general expression could have
effects or fail on rows the frame lookup would never visit."
  (let* ((kind (getf function :kind))
         (inputs (getf function :input))
         (column (first inputs))
         (offset (second inputs))
         (remaining (case kind
                      (:first-value 1)
                      (:nth-value (when (eq (first offset) :const) (second offset)))
                      (:last-value nil)))
         (bytes (and (eq (first column) :col) (window-history-value-bytes column)))
         ;; LAST_VALUE may hold both copies while replacing a string.
         (charge (when bytes (+ 128 (if (eq kind :last-value) (* 2 bytes) bytes)))))
    (when (and charge (<= charge budget)
               (or (eq kind :last-value) (and (integerp remaining) (plusp remaining))))
      (let ((source (1- (second column)))
            (ignore-nulls (eq (getf function :null-treatment) :ignore)))
        (values
         (lambda (row)
           (when (or (null remaining) (plusp remaining))
             (let ((value (aref row source)))
               (unless (and ignore-nulls (eq value +null+))
                 (when (or (null remaining) (zerop (decf remaining)))
                   (setf (svref results index) (copy-query-sort-value value)))))))
         charge)))))

(defun bind-terminal-window-values (functions indices)
  "Reduce fixed frame lookups and COUNT(*) in one pass. Require a tail
lookup or count so the first output already needs the entire input.
Leave filtered counts and other transitions on the ordinary path to
preserve evaluation order relative to reading the partition."
  (unless (some (lambda (fn) (member (getf fn :kind) '(:last-value :count))) functions)
    (return-from bind-terminal-window-values nil))
  (let ((results (make-array (length functions) :initial-element +null+))
        (budget (effective-query-work-memory-bytes))
        (readers nil)
        (counts nil))
    (loop for fn in functions for index from 0
          do (case (getf fn :kind)
               (:count
                (when (or (getf fn :input) (getf fn :aggregate-filter))
                  (return-from bind-terminal-window-values nil))
                (push index counts))
               ((:first-value :last-value :nth-value)
                (multiple-value-bind (reader bytes)
                    (bind-terminal-window-endpoint fn results index budget)
                  (unless reader (return-from bind-terminal-window-values nil))
                  (decf budget bytes)
                  (push reader readers)))
               (otherwise (return-from bind-terminal-window-values nil))))
    (lambda (input)
      (let ((count 0))
        (map-sql-iterator input (lambda (row)
                                  (incf count)
                                  (dolist (reader readers) (funcall reader row))))
        (dolist (index counts) (setf (svref results index) count))
        (values (when (plusp count)
                  (map 'vector (lambda (index) (svref results index)) indices))
                count)))))

(defun bind-window-history (function budget)
  "For a backward reference to a bare column, save just the preceding
values that can still be requested. Skipping NULLs advances the ring
only on non-NULL input. An ignored NULL can expose the same result
again, so detach that output before handing it to the caller."
  (let ((back (fixed-window-lookback function)))
    (unless (and back (< 0 back array-dimension-limit)) (return-from bind-window-history nil))
    (let* ((inputs (getf function :input))
           (column (first inputs))
           (bytes (and (eq (first column) :col) (window-history-value-bytes column)))
           (charge (when bytes (+ 128 (* bytes back)))))
      (when (and charge (<= charge budget))
        (let ((history nil) (count 0) (next 0)
                            (skip (eq (getf function :null-treatment) :ignore))
                            (fallback (bind-window-value-argument (third inputs)))
                            (source (1- (second column))) (target (getf function :slot)))
          (values
           (lambda (row reset)
             (unless history (setf history (make-array back)))
             (when reset (setf count 0 next 0))
             (let* ((value (aref row source))
                    (keep (not (and skip (eq value +null+))))
                    (result (cond ((= count back)
                                   (if keep (svref history next)
                                       (copy-query-sort-value (svref history next))))
                                  (fallback (funcall fallback row nil *query-row-presence*))
                                  (t +null+))))
               (when keep
                 (setf (svref history next) (copy-query-sort-value value))
                 (when (< count back) (incf count))
                 (when (= (incf next) back) (setf next 0)))
               (setf (aref row target) result)))
           charge))))))

(defun make-window-history-iterator (input stage functions)
  "Use bounded column histories for sorted input, including order inherited
from a previous stage. Unordered sources retain normal peer lookahead.
Range offsets require separate frame validation."
  (when (and (not *datum-origin-capture*) (getf stage :sort-required)
             (not (eq (first (getf stage :frame)) :range-offset)))
    (let ((budget (effective-query-work-memory-bytes))
          (key-count (length (getf stage :partition)))
          (partition nil)
          (projectors nil))
      (dolist (function functions)
        (multiple-value-bind (project bytes) (bind-window-history function budget)
          (unless project (return-from make-window-history-iterator nil))
          (decf budget bytes)
          (push project projectors)))
      (setf projectors (nreverse projectors))
      (make-mapping-sql-iterator
       (make-window-stage-source input stage)
       (lambda (item)
         (let* ((key (car item)) (row (cdr item))
                                 (reset (and (plusp key-count)
                                             (or (null partition) (not (window-key-prefix-equal-p partition key key-count))))))
           (when reset (setf partition (subseq key 0 key-count)))
           (dolist (project projectors) (funcall project row reset))
           (values row t)))))))

(defun make-window-plan-iterator (input stage)
  (let* ((functions (getf stage :functions))
         (invalid (find-if #'window-invalid-null-treatment-p functions))
         (aggregates (remove-if-not #'window-aggregate-descriptor-p functions)))
    (cond ((and (not invalid) (every #'window-distribution-function-p functions))
           (make-window-distribution-iterator (make-window-stage-source input stage) stage))
          ;; Ranking-only stages can skip the offset expression, as in C.
          ((or (some #'window-distribution-function-p functions)
               (some #'window-row-value-function-p functions)
               (and aggregates (eq (first (getf stage :frame)) :range-offset)))
           (or (and (not aggregates) (make-window-history-iterator input stage functions))
               (make-buffered-window-stage input stage aggregates)))
          (t (make-window-group-iterator input stage functions aggregates invalid)))))
