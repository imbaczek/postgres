;;;; Own replay readers and adopt sorted input as window partitions.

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
    (cons (car item) (if (scalar-replay-row-p row) (copy-seq row) (copy-query-datum row)))))

(defun window-lookup-item (item)
  "A lookup can expose values to expressions, but never writes an output slot.
Scalar payloads survive a spill unchanged. Detach mutable values first."
  (if (scalar-replay-row-p (cdr item)) item (cons (car item) (copy-query-datum (cdr item)))))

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
                     (ecase mode (:output (values (window-output-item item) t nil nil (copy-query-datum (cdr entry))))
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

(defun window-item-transferable-p (item)
  "Stage decoration owns both vectors, but mutable slots can belong to the source."
  (and (scalar-replay-row-p (car item)) (scalar-replay-row-p (cdr item))))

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
    (labels ((bounds (key-p)
               (setf start (cdr cursor))
               (multiple-value-bind (end key exhausted-p)
                   (window-sort-partition-bounds index start key-count key-p)
                 (setf (cdr cursor) end)
                 (when exhausted-p
                   (setf (car cursor) nil))
                 (values (- end start) key)))
             (fetch (ordinal scratch)
               (let ((item (compact-sort-index-item index (+ start ordinal)
                                                    (if scratch (car scratch) envelope) scratch)))
                 (if scratch (setf (car scratch) item) (setf envelope item))
                 (cons (query-sort-item-row item) (query-sort-item-with-metadata-presence item)))))
      (multiple-value-bind (count key) (bounds t)
        (let ((store (make-indexed-replay-view count #'fetch)))
          (values store key
                  (when (car cursor)
                    (lambda ()
                      (when (car cursor)
                        (setf (query-row-spool-count (query-replay-store-spool store)) (bounds nil))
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

(defun close-window-partition-resources (store close-frame close-values)
  "Release frame state and NULL caches before closing their replay store."
  (unwind-protect
       (unwind-protect
            (when close-frame (funcall close-frame))
         (when close-values (funcall close-values)))
    (when store (close-query-replay-store store))))

(defun window-partition-size (store row-value-p)
  "Include any trimmed prefix and finish lazy lookahead before counting."
  (when (and row-value-p (not (query-replay-store-eof-p store)))
    (ensure-query-replay-row store nil))
  (+ (query-replay-store-first-index store)
     (query-row-spool-count (query-replay-store-spool store))))
