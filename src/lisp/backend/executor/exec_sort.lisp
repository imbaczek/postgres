;;;; exec_sort.lisp -- External sort runs, bounded top-N, and sort memory.

(in-package #:pg)

(declaim (inline query-sort-item-key))

(defun query-sort-item-key (item entry position)
  "Get an evaluated key, a projected slot, or a single ordered-aggregate datum."
  (let ((keys (query-sort-item-keys item)))
    (cond ((eq keys t) (query-sort-item-row item))
          (keys (aref keys position))
          (t (sort-output-value (car entry) (query-sort-item-row item))))))

(defun select-sort-item-less-p (left right order)
  (loop for entry in order
        for position from 0
        for comparison =
                       (order-key-compare (query-sort-item-key left entry position)
                                          (query-sort-item-key right entry position)
                                          (cdr entry) (car entry))
        unless (zerop comparison) return (minusp comparison)
          finally (return (< (query-sort-item-sequence left) (query-sort-item-sequence right)))))

(defconstant +radix-sort-chunk-positions+ 65536
  "Bound the number of row positions processed without an interrupt poll.")

(defconstant +query-sort-buckets+ 256
  "One byte of key range. Require at least one row per directory slot on average.")

(defun query-sort-partition-bounds (items entry)
  "Check the leading key range before detaching any list cells."
  (when (and entry (nthcdr (1- +query-sort-buckets+) items))
    (loop with low = most-positive-fixnum
          with high = most-negative-fixnum
          for item in items
          for count fixnum from 1
          for key = (query-sort-item-key item entry 0)
          unless (typep key 'fixnum) return nil
            when (zerop (mod count +radix-sort-chunk-positions+)) do (check-for-interrupts)
              do (setf low (min low key)
                       high (max high key))
          when (>= (- high low) +query-sort-buckets+) return nil
            finally (return (values low high)))))

(defun sort-query-items (items order)
  "Destructively sort a run, retaining the sequence number as the final key.
Like tuplesort.c's radix sort, partition on the leading integer key before
comparing ties. For a narrow range one byte suffices. Reuse the list cells
and a fixed directory. The compact radix sorter requires two integer key arrays
and two permutation arrays, which ordinary runs do not own."
  (flet ((less (left right) (select-sort-item-less-p left right order)))
    (multiple-value-bind (low high) (query-sort-partition-bounds items (first order))
      (unless low
        (return-from sort-query-items (stable-sort items #'less)))
      (let* ((buckets (make-array +query-sort-buckets+ :initial-element nil))
             (entry (first order))
             (descending (order-descending-p (cdr entry)))
             (width (- high low))
             (result nil))
        (declare (dynamic-extent buckets))
        ;; Each bucket builds backwards. Concatenate from the last key
        ;; towards the first, restoring input order within equal keys.
        (loop for count fixnum from 1 while items
              when (zerop (mod count +radix-sort-chunk-positions+)) do (check-for-interrupts)
                do (let* ((cell items)
                          (index (- (query-sort-item-key (car cell) entry 0) low)))
                     (setf items (cdr cell)
                           (cdr cell) (svref buckets index)
                           (svref buckets index) cell)))
        (loop for i from 0 to width
              for index = (if descending i (- width i))
              for bucket = (nreverse (svref buckets index))
              when bucket
                do (when (loop for (first second) on bucket
                               for count fixnum from 1
                               when (zerop (mod count +radix-sort-chunk-positions+))
                                 do (check-for-interrupts)
                                 thereis (and second (less second first)))
                     (setf bucket (stable-sort bucket #'less)))
                   (setf result (nconc bucket result)))
        result))))

(defun query-sort-run-bounds (path first last order)
  "Describe the run by its file and leading integer range. NIL denotes a resident run."
  (let ((start (and order first (query-sort-item-key first (first order) 0)))
        (end (and order last (query-sort-item-key last (first order) 0))))
    (values path (and (typep start 'fixnum) start) (and (typep end 'fixnum) end))))

(defun append-sort-spill-record (output pathname buffer used item)
  "Batch complete frames in a private run, flushing before a large or textual record."
  (let ((size (encode-query-sort-spill-item item buffer used)))
    (cond (size (+ used size))
          (t
           (if (zerop used)
               (write-text-sort-spill-item output pathname item)
               (progn
                 (write-compact-sort-spill-frame output pathname buffer 0 used)
                 (write-query-sort-spill-item output pathname buffer item)))
           0))))

(defun write-query-sort-run (items order &optional (buffer (make-query-sort-spill-buffer)))
  "Write a stable sorted run and return its path and leading fixnum bounds."
  (let ((sorted (sb-sys:with-interrupts
                  (sort-query-items items order)))
        (last-item nil)
        (owned nil)
        (complete nil))
    (flet ((register-run (path) (setf owned path)))
      (unwind-protect
           (multiple-value-prog1
               (sb-sys:with-interrupts
                 (with-query-temp-output (pathname output t #'register-run)
                   ;; A run is private until close. Account for complete frames
                   ;; together, flushing before a large or textual record.
                   (let ((used 0))
                     (dolist (item sorted)
                       (setf used (append-sort-spill-record output pathname buffer used item))
                       (setf last-item item))
                     (when (plusp used)
                       (write-compact-sort-spill-frame output pathname buffer 0 used)))
                   (query-sort-run-bounds pathname (first sorted) last-item order)))
             (setf complete t))
        (unless complete
          (when owned (delete-query-temp-file owned)))))))

(defun disjoint-query-sort-runs (runs descending-p)
  "Return runs in key order when their leading integer key ranges are disjoint.
Strict separation lets the caller stream whole runs without comparing rows
across runs, while preserving the order of equal keys."
  (when (every (lambda (run) (and (second run) (third run))) runs)
    (let* ((less-p (if descending-p #'> #'<))
           (ordered (stable-sort (copy-list runs) less-p :key #'second)))
      (when (loop for (run next) on ordered
                  always (or (null next) (funcall less-p (third run) (second next))))
        ordered))))

(defun make-query-sort-merge-iterator (runs order &key delete-runs-p read-item reuse-mode resident item-less-p)
  "Pull stable sort items from runs, keeping one decoded item per input.
ITEM-LESS-P compares custom READ-ITEM results without SQL sort envelopes.
RESIDENT supplies one sorted list, represented by a heap entry with no input stream.
Ordinary items own their payloads and share one decode buffer.
READ-ITEM supplies a custom decoder for intermediate merges. With REUSE-MODE
it also receives the consumed item, or NIL on the first read from a run.
REUSE-MODE permits overwriting the consumed item on the next pull.
:ENVELOPE preserves its payloads, T also recycles them, and NIL disables reuse.
The iterator closes inputs at EOF and closes any active inputs on teardown.
DELETE-RUNS-P also releases exhausted run files and removes the remaining
runs at teardown, including after an early stop."
  (let ((heap (make-array (+ (length runs) (if resident 1 0))))
        (streams nil)
        (buffer nil)
        (count 0)
        (initialized nil))
    (labels ((read-next (input &optional consumed-item)
               (if read-item
                   (if reuse-mode (funcall read-item input buffer consumed-item)
                       (funcall read-item input buffer))
                   (read-query-sort-spill-item input buffer nil nil consumed-item reuse-mode)))
             (less-p (left right)
               (if item-less-p
                   (funcall item-less-p (car left) (car right))
                   (select-sort-item-less-p (car left) (car right) order)))
             (sift-down (position)
               (let ((entry (aref heap position)))
                 (loop for left = (1+ (* 2 position))
                       while (< left count)
                       for right = (1+ left)
                       for child = (if (and (< right count)
                                            (less-p (aref heap right) (aref heap left)))
                                       right left)
                       while (less-p (aref heap child) entry)
                       do (setf (aref heap position) (aref heap child)
                                position child))
                 (setf (aref heap position) entry)))
             (retire-input (input)
               (let ((path (and delete-runs-p (query-temp-owned-stream-pathname input))))
                 (finish-query-temp-stream input t)
                 (setf streams (delete input streams :test #'eq :count 1))
                 (when path
                   (delete-query-temp-file path)
                   ;; A failed unlink keeps the path for teardown to retry.
                   (unless (member path *query-temp-files* :test #'equal)
                     (setf runs (remove path runs :test #'equal :count 1))))))
             (initialize ()
               (setf buffer (make-query-sort-spill-buffer))
               (dolist (path runs)
                 (let ((input (sb-sys:without-interrupts
                                (let ((stream (open-query-temp-input path t)))
                                  (push stream streams)
                                  stream))))
                   (let ((item (read-next input)))
                     (if (eq item +query-spill-eof+)
                         (retire-input input)
                         (progn
                           (setf (aref heap count) (cons item input))
                           (incf count))))))
               (when resident
                 (setf (aref heap count) (cons (pop resident) nil))
                 (incf count))
               (loop for position downfrom (1- (floor count 2)) to 0
                     do (sift-down position))
               (setf initialized t))
             (advance ()
               (when (plusp count)
                 (let* ((entry (aref heap 0))
                        (next (if (cdr entry)
                                  (read-next (cdr entry) (when reuse-mode (car entry)))
                                  (or (pop resident) +query-spill-eof+))))
                   (if (eq next +query-spill-eof+)
                       (progn
                         (when (cdr entry) (retire-input (cdr entry)))
                         (decf count)
                         (setf (aref heap 0) (aref heap count)
                               (aref heap count) nil))
                       (setf (car entry) next))
                   (when (plusp count) (sift-down 0))))))
      (make-sql-iterator
       (lambda ()
         ;; Refill only when the consumer requests another item.
         (if initialized (advance) (initialize))
         (when (plusp count)
           (values (car (aref heap 0)) t)))
       nil
       (lambda ()
         (dolist (stream streams)
           (finish-query-temp-stream stream nil))
         (when delete-runs-p
           (dolist (path runs) (delete-query-temp-file path))))))))

(defun make-disjoint-query-sort-iterator (runs &optional reuse-mode resident)
  "Pull strictly ordered runs, reclaiming each file before opening the next.
A run with no pathname consumes the sorted RESIDENT list.
REUSE-MODE permits overwriting the consumed item on the next pull.
:ENVELOPE preserves its payloads, T also recycles them, and NIL disables reuse."
  (let ((input nil)
        (path nil)
        (consumed-item nil)
        (buffer (make-query-sort-spill-buffer)))
    (make-sql-iterator
     (lambda ()
       (loop
         (unless input
           (unless runs (return))
           (unless (caar runs)
             (let ((item (pop resident)))
               (unless resident (pop runs))
               (return (values item t))))
           (sb-sys:without-interrupts
             (setf path (first (pop runs))
                   input (open-query-temp-input path t))))
         (let ((item (read-query-sort-spill-item input buffer nil nil consumed-item reuse-mode)))
           (unless (eq item +query-spill-eof+)
             (when reuse-mode (setf consumed-item item))
             (return (values item t))))
         (finish-query-temp-stream input t)
         (delete-query-temp-file path)
         (setf input nil path nil consumed-item nil)))
     nil
     (lambda ()
       (unwind-protect (finish-query-temp-stream input nil)
         (when path (delete-query-temp-file path))
         (dolist (run runs) (when (first run) (delete-query-temp-file (first run)))))))))

(defun stream-query-sort-runs (runs order callback &optional read-item)
  (let ((iterator (make-query-sort-merge-iterator runs order :read-item read-item)))
    (unwind-protect (map-sql-iterator iterator callback)
      (close-sql-iterator iterator))))

(defun projected-sort-merge-key-slots (order)
  "Map each projected integer slot to its positions in the merge key vector."
  (when (and order
             (every (lambda (entry)
                      (let ((expression (car entry)))
                        (and (consp expression)
                             (eq (first expression) :sort-output)
                             (typep (second expression) '(integer 1 32))
                             (member (expr-type expression) '(:int2 :int4 :int8)))))
                    order))
    (let ((slots (make-array (reduce #'max order :key #'cadar) :initial-element nil)))
      (loop for entry in order for index from 0
            do (push index (svref slots (1- (cadar entry)))))
      slots)))

(defun make-projected-sort-merge-reader (order max-item-bytes)
  "Reuse the frame, key vector and sort item while merging one run into another.
The ordinary item charge covers the frame plus the retained metadata. A stream
with an ineligible frame switches to owning reads for the rest of that run."
  (let* ((slots (and max-item-bytes (projected-sort-merge-key-slots order)))
         (key-count (length order))
         ;; Reserve the frame and item metadata, the key slots, and a box
         ;; for each bigint that falls outside the fixnum range.
         (boxed-key-bytes
           (when slots
             (loop for entry in order
                   sum (case (expr-type (car entry))
                         (:int4 (load-time-value (sb-ext:primitive-object-size -2147483648) t))
                         (:int8 (load-time-value
                                 (sb-ext:primitive-object-size -9223372036854775808) t))
                         (otherwise 0)))))
         ;; Frame, item and array headers use 112 bytes. Account for both
         ;; variable-size array bodies in 16-byte allocation units.
         (capacity (when slots
                     (let ((available (- max-item-bytes 112 boxed-key-bytes
                                         (* 16 (ceiling key-count 2)))))
                       (min 512 (* 16 (floor available 16)))))))
    (when (and capacity (>= capacity 3))
      (let ((frames (make-hash-table :test #'eq)))
        (lambda (input buffer)
          (multiple-value-bind (frame present) (gethash input frames)
            (unless present
              (setf frame (make-sort-merge-frame capacity slots key-count)
                    (gethash input frames) frame))
            (let ((item (read-query-sort-spill-item input buffer nil frame)))
              (cond ((eq item +query-spill-eof+) (remhash input frames))
                    ((and frame (not (eq item (sort-merge-frame-item frame))))
                     (setf (gethash input frames) nil)))
              item)))))))

(defun merge-query-sort-runs (runs order &optional (register-run #'identity) max-item-bytes)
  "Register the new run before writing it and delete inputs after it closes."
  (let ((merged
          (with-query-temp-output (pathname output t register-run)
            (let ((buffer (make-query-sort-spill-buffer)))
              (stream-query-sort-runs
               runs order
               (lambda (item)
                 (let ((row (query-sort-item-row item)))
                   (if (sort-merge-frame-p row)
                       (let ((bytes (sort-merge-frame-bytes row)))
                         (write-compact-sort-spill-frame output pathname bytes 0
                                                         (compact-sort-frame-end bytes 0)))
                       (write-query-sort-spill-item output pathname buffer item)))
                 nil)
               (make-projected-sort-merge-reader order max-item-bytes)))
            pathname)))
    (dolist (path runs)
      (delete-query-temp-file path))
    merged))

(defun merge-query-sort-run-pass (runs order fan-in register-run &optional max-item-bytes)
  "Reduce RUNS to the final fan-in or by one full pass when more are needed.
Carry runs that do not need merging forward without rewriting their records."
  (let* ((count (length runs))
         (target (max fan-in (ceiling count fan-in)))
         (reductions-left (- count target))
         (merged
           (loop while (plusp reductions-left)
                 for width = (min fan-in (1+ reductions-left))
                 for group = (loop repeat width collect (pop runs))
                 collect (merge-query-sort-runs group order register-run max-item-bytes)
                 do (decf reductions-left (1- width)))))
    (nconc merged runs)))

(declaim (inline sql-grouping-value-equal-p))

(defun sql-grouping-value-equal-p (left right)
  "Compare grouping or peer values with SQL NULLs-not-distinct equality."
  (cond ((and (integerp left) (integerp right)) (= left right))
        ((or (eq left +null+) (eq right +null+)) (eq left right))
        (t (sql-compare "=" left right))))

(defun grouping-rows-equal-p (keys left right)
  "Compare grouping keys in LEFT and RIGHT using SQL not-distinct semantics.
Two NULLs match, and one NULL does not. As in C ExecBuildGroupingEqual, visit
the least significant key first and stop at the first unequal key. Record
equality likewise stops at the first unequal field; an error in a later field
is raised only if comparison reaches it."
  (loop for key in (reverse keys)
        for a = (eval-expr key left)
        for b = (eval-expr key right)
        always (sql-grouping-value-equal-p a b)))

(defun datum-origins-for-spill (origins)
  "Represent detached origins with ordinary vectors and lists for sort/spill."
  (when origins
    (map 'vector
         (lambda (origin)
           (when origin
             (list (datum-origin-external-p origin)
                   (and (datum-origin-compressed origin)
                        (heap-compressed-varlena-payload (datum-origin-compressed origin)))
                   (datum-origin-descriptor origin))))
         origins)))

(defun datum-origins-from-spill (origins)
  "Restore owned detached origins after a row has been copied or spilled."
  (when origins
    (map 'vector
         (lambda (origin)
           (when origin
             (make-datum-origin :external-p (first origin)
                                :compressed (and (second origin)
                                                 (make-heap-compressed-varlena :payload (copy-seq (second origin))))
                                :descriptor (and (third origin) (copy-seq (third origin))))))
         origins)))

(defun projected-top-n-item (item)
  "Keep evaluated sort keys even when they refer to unprojected columns."
  (make-query-sort-item (select-top-n-item-sequence item)
                        (select-top-n-item-keys item)
                        (select-top-n-item-row item)))

(defun projected-top-n-item-size (item)
  "Charge the projected run record without allocating it on every heap update."
  (+ (load-time-value (query-spill-record-size #()) t)
     (query-spill-value-size (select-top-n-item-sequence item))
     (query-spill-value-size (select-top-n-item-keys item))
     (query-spill-value-size (select-top-n-item-row item))))

(defun top-n-spill-item (item)
  (let ((row (select-top-n-item-row item)))
    (make-query-sort-item-with-metadata (select-top-n-item-sequence item)
                                        (select-top-n-item-keys item)
                                        (if (consp row) row (cons row row))
                                        (datum-origins-for-spill (select-top-n-item-origins item))
                                        (select-top-n-item-presence item))))

(defun top-n-spill-item-size (item)
  "Charge the spill record and metadata vector without constructing that vector."
  (let ((row (select-top-n-item-row item)))
    (+ (load-time-value (query-spill-record-size #()) t)
       (query-spill-value-size (select-top-n-item-sequence item))
       (query-spill-value-size (select-top-n-item-keys item))
       (cond ((simple-vector-p row)
              (+ +query-spill-cons-overhead+ (* 2 (query-spill-value-size row))))
             ((and (consp row) (simple-vector-p (car row)) (simple-vector-p (cdr row)))
              (let ((projected-bytes (query-spill-value-size (car row))))
                ;; A shared vector is still serialized in both positions.
                (+ +query-spill-cons-overhead+ projected-bytes
                   (if (eq (car row) (cdr row))
                       projected-bytes
                       (query-spill-value-size (cdr row))))))
             (t (query-spill-value-size row)))
       (query-spill-value-size (datum-origins-for-spill (select-top-n-item-origins item)))
       (query-spill-value-size (select-top-n-item-presence item)))))

(defun top-n-item-size-bound (columns slot)
  "Bound the spill charge for a single-key scan using its retained columns.
Charging both source and output is conservative for projection-only sorts."
  (let* ((null-size (load-time-value (query-spill-value-size +null+) t))
         (integer-size (load-time-value (query-spill-value-size #xffffffffffffffff) t))
         (uuid-size (load-time-value
                     (query-spill-value-size (sql-uuid-input "00000000-0000-0000-0000-000000000000")) t))
         (sizes (map 'vector
                     (lambda (column)
                       (case (pg-column-type column)
                         ((:int2 :int4 :int8) (max null-size integer-size))
                         (:uuid (max null-size uuid-size))
                         (:varchar
                          (let ((limit (sql-varchar-typmod-length (or (pg-column-typmod column) -1))))
                            (when limit
                              ;; The typmod counts characters. A wide string uses four bytes each.
                              (max null-size (query-spill-value-size (pg-column-missing-value column))
                                   (+ (load-time-value (query-spill-value-size "") t) (* 4 limit))))))))
                     columns)))
    (when (and (< -1 slot (length sizes)) (every #'identity sizes))
      ;; A scan visits each line pointer once in a 32-bit block address space.
      ;; Source presence contains one fixnum ID and origin capture is disabled.
      (+ (load-time-value (query-spill-record-size #()) t)
         integer-size
         (+ +query-spill-vector-overhead+ (aref sizes slot))
         +query-spill-cons-overhead+
         (* 2 (+ +query-spill-vector-overhead+ (reduce #'+ sizes)))
         (load-time-value (query-spill-value-size nil) t)
         (+ +query-spill-vector-overhead+ integer-size)))))

(defun projected-sort-value-charge (value)
  "Estimate storage retained outside the parent slot of a projected sort value.
Complex values keep the generic estimate because their backing storage varies."
  (typecase value
    ((or fixnum symbol character) 0)
    (cons
     ;; Metadata sorts pair the projection with its source. A spill can
     ;; decode them independently even when the input shared both vectors.
     (if (and (simple-vector-p (car value)) (simple-vector-p (cdr value)))
         (+ 16 (projected-sort-value-charge (car value))
            (projected-sort-value-charge (cdr value)))
         (query-spill-value-size value)))
    (simple-base-string (+ 32 (length value)))
    (simple-vector
     (+ 24 (* 8 (length value))
        (loop for element across value sum (projected-sort-value-charge element))))
    (otherwise (query-spill-value-size value))))

(defun projected-sort-item-charge (item)
  "Charge the run's list cell and the projected item it retains."
  (+ 16 (projected-sort-value-charge item)))

(defmacro do-radix-sort-positions ((position size &optional (poll-first-p t)) &body body)
  "Poll between chunks while visiting positions in order.
POLL-FIRST-P is a macro option. Omit the first poll when a preceding loop checked it."
  (let ((start (gensym "START"))
        (end (gensym "END"))
        (count (gensym "COUNT")))
    `(let ((,count ,size))
       (declare (type fixnum ,count))
       (if (<= ,count +radix-sort-chunk-positions+)
           (progn
             ,@(when poll-first-p '((check-for-interrupts)))
             (loop for ,position fixnum below ,count do (progn ,@body)))
           (loop with ,start fixnum = 0
                 while (< ,start ,count)
                 do ,(if poll-first-p '(check-for-interrupts)
                         `(unless (zerop ,start) (check-for-interrupts)))
                    (let ((,end (+ ,start (min +radix-sort-chunk-positions+ (- ,count ,start)))))
                      (declare (type fixnum ,end))
                      (loop for ,position fixnum from ,start below ,end
                            do (progn ,@body))
                      (setf ,start ,end)))))))

(defun radix-sort-integer-pair-indices (indices scratch buckets leading trailing descending-leading-p descending-trailing-p)
  "Stably sort identity INDICES by signed integer keys.
Return the permutation in INDICES or SCRATCH. The caller budgets both arrays
and the 256-entry histogram in BUCKETS."
  (declare (type (simple-array (unsigned-byte 32) (*)) indices scratch buckets)
           (ignorable buckets)
           (optimize (speed 3) (safety 1)))
  (let ((size (length indices))
        (input indices) (output scratch))
    ;; SORT-KEY's expansion uses these bindings.
    (declare (ignorable size output))
    (macrolet ((sort-key (keys reverse-p type shifts)
                 `(let ((keys (the (simple-array (signed-byte ,type) (*)) ,keys)))
                    (dolist (shift ,shifts)
                      (declare (type (integer 0 56) shift))
                      (let ((mask (logxor (if ,reverse-p 255 0)
                                          (if (= shift ,(- type 8)) 128 0))))
                        (declare (type (unsigned-byte 8) mask))
                        (fill buckets 0)
                        (do-radix-sort-positions (index size)
                          (let* ((key (aref keys index))
                                 (digit (logxor mask (ldb (byte 8 shift) key))))
                            (declare (type (signed-byte ,type) key)
                                     (type (unsigned-byte 8) digit))
                            (incf (aref buckets digit))))
                        (unless (find size buckets)
                          (loop with offset fixnum = 0 for digit fixnum below 256
                                do (incf offset (shiftf (aref buckets digit) offset)))
                          (do-radix-sort-positions (position size nil)
                            (let* ((index (aref input position))
                                   (key (aref keys index))
                                   (digit (logxor mask (ldb (byte 8 shift) key))))
                              (declare (type (unsigned-byte 32) index)
                                       (type (signed-byte ,type) key)
                                       (type (unsigned-byte 8) digit))
                              (setf (aref output (aref buckets digit)) index)
                              (incf (aref buckets digit))))
                          (rotatef input output)))))))
      (flet ((order (keys reverse-p)
               (etypecase keys
                 ((simple-array (signed-byte 32) (*))
                  (sort-key keys reverse-p 32 '(0 8 16 24)))
                 ((simple-array (signed-byte 64) (*))
                  (sort-key keys reverse-p 64 '(0 8 16 24 32 40 48 56))))))
        (when trailing (order trailing descending-trailing-p))
        (order leading descending-leading-p)))
    input))

(defun open-query-sort-runs (runs order memory-limit max-item-bytes publish &optional reuse-mode resident)
  "Open sorted RUNS and publish their reader before admitting interrupts."
  (let* ((all-runs (if resident
                       (cons (multiple-value-list (query-sort-run-bounds nil (first resident) (car (last resident)) order)) runs)
                       runs))
         (disjoint (disjoint-query-sort-runs all-runs (order-descending-p (cdar order)))))
    (if disjoint
        (sb-sys:without-interrupts
          (let ((reader (make-disjoint-query-sort-iterator disjoint reuse-mode resident)))
            (funcall publish reader)
            (values reader :external-runs)))
        (let* ((paths (mapcar #'first runs))
               (owned paths)
               (complete nil)
               ;; Allow two inputs even if one row exceeds work_mem.
               (fan-in (min +query-sort-merge-fan-in+
                            (max 2 (floor memory-limit max-item-bytes)))))
          (flet ((register-run (path) (push path owned)))
            (unwind-protect
                 (progn
                   (loop while (> (length paths) fan-in)
                         do (setf paths (merge-query-sort-run-pass paths order fan-in #'register-run max-item-bytes)))
                   (sb-sys:without-interrupts
                     (let ((reader (make-query-sort-merge-iterator paths order :delete-runs-p t
                                                                               :resident resident :reuse-mode reuse-mode)))
                       (funcall publish reader)
                       (setf complete t)
                       (values reader :external-merge))))
              (unless complete
                (dolist (path owned) (delete-query-temp-file path)))))))))

(defstruct query-sort-run-buffer
  order memory-limit items
  ;; Logical row charge for the ordinary path, tracked even in compact mode.
  (bytes 0) (max-item-bytes 1) runs spill-buffer
  compact-key-slots (compact-key-bytes 4) compact-run)

(defstruct compact-sort-run
  (frames (make-array 0 :element-type '(unsigned-byte 8)))
  (leading (make-array 0 :element-type '(signed-byte 32)))
  (trailing (make-array 0 :element-type '(signed-byte 32)))
  (offsets (make-array 0 :element-type '(unsigned-byte 32)))
  (key-bytes 4) (count 0) (used 0) pack-row unpack-row item-charge)

(defconstant +compact-sort-run-fixed-bytes+
  (+ +query-sort-spill-buffer-size+ 1024 512))

(defun compact-sort-key-slots (order)
  "Return the two projected integer slots and their required array width in bytes."
  (when (= 2 (length order))
    (loop with key-bytes = 4
          for entry in order
          for key = (car entry)
          for type = (expr-type key)
          unless (and (eq (first key) :sort-output)
                      (member type '(:int2 :int4 :int8)))
            do (return nil)
          when (eq type :int8) do (setf key-bytes 8)
            collect (1- (second key)) into slots
          finally (return (values slots key-bytes)))))

(defconstant +compact-sort-run-permutation-entry-bytes+ 8
  "Bytes per row reserved for the two unsigned 32-bit permutation arrays.")

(defun compact-sort-run-index-entry-bytes (key-bytes)
  "Charge each retained row for its 32-bit offset and both integer keys."
  (+ 4 (* 2 key-bytes)))

(defun grow-compact-sort-run-keys (run budget)
  (let* ((old (length (compact-sort-run-offsets run)))
         (key-bytes (compact-sort-run-key-bytes run))
         (entry-bytes (compact-sort-run-index-entry-bytes key-bytes))
         (element-type (if (= key-bytes 8) '(signed-byte 64) '(signed-byte 32)))
         (available (- budget +compact-sort-run-fixed-bytes+
                       (length (compact-sort-run-frames run)) (* entry-bytes old)))
         (new (min (floor available (+ entry-bytes +compact-sort-run-permutation-entry-bytes+)) (max 64 (* 2 old)))))
    ;; Old key arrays remain live until copying completes. The two
    ;; permutation arrays are reserved here and allocated at seal.
    (when (> new old)
      (let ((leading (make-array new :element-type element-type))
            (trailing (make-array new :element-type element-type))
            (offsets (make-array new :element-type '(unsigned-byte 32))))
        (replace leading (compact-sort-run-leading run))
        (replace trailing (compact-sort-run-trailing run))
        (replace offsets (compact-sort-run-offsets run))
        (setf (compact-sort-run-leading run) leading
              (compact-sort-run-trailing run) trailing
              (compact-sort-run-offsets run) offsets)
        t))))

(defun grow-compact-sort-run-frames (run required budget)
  (let* ((frames (compact-sort-run-frames run))
         (old (length frames))
         (available (- budget +compact-sort-run-fixed-bytes+ old
                       (* (+ (compact-sort-run-index-entry-bytes (compact-sort-run-key-bytes run))
                             +compact-sort-run-permutation-entry-bytes+)
                          (length (compact-sort-run-offsets run)))))
         (new (min available (max required 4096 (* 2 old)))))
    (when (>= new required)
      (let ((replacement (make-array new :element-type '(unsigned-byte 8))))
        (replace replacement frames :end2 (compact-sort-run-used run))
        (setf (compact-sort-run-frames run) replacement)))))

(defun query-sort-run-spill-workspace (buffer)
  "Return the run builder's bounded encoding scratch."
  (or (query-sort-run-buffer-spill-buffer buffer)
      (setf (query-sort-run-buffer-spill-buffer buffer) (make-query-sort-spill-buffer))))

(defun stage-compact-sort-run-item (buffer run item leading trailing budget)
  "Copy ITEM into the run and return :ACCEPTED, :FULL, or :UNSUPPORTED."
  (let ((index (compact-sort-run-count run))
        (start (compact-sort-run-used run)))
    (unless (or (< index (length (compact-sort-run-offsets run)))
                (grow-compact-sort-run-keys run budget))
      (return-from stage-compact-sort-run-item :full))
    (let ((size (encode-query-sort-spill-item
                 item (compact-sort-run-frames run) start
                 (min (+ start +query-sort-spill-buffer-size+)
                      (length (compact-sort-run-frames run))))))
      (unless size
        (let ((scratch (query-sort-run-spill-workspace buffer)))
          (setf size (encode-query-sort-spill-item item scratch))
          (unless size (return-from stage-compact-sort-run-item :unsupported))
          (let ((end (+ start size)))
            (unless (grow-compact-sort-run-frames run end budget)
              (return-from stage-compact-sort-run-item :full))
            (replace (compact-sort-run-frames run) scratch :start1 start :end1 end :end2 size))))
      (setf (aref (compact-sort-run-offsets run) index) start
            (aref (compact-sort-run-leading run) index) leading
            (aref (compact-sort-run-trailing run) index) trailing)
      (incf (compact-sort-run-count run))
      (incf (compact-sort-run-used run) size)
      :accepted)))

(defun compact-sort-frame-end (frames start)
  (+ start (logior (ash (aref frames start) 8) (aref frames (1+ start)))))

(defun compact-sort-run-frame-bounds (run index)
  (let ((start (aref (compact-sort-run-offsets run) index)))
    (values start (compact-sort-frame-end (compact-sort-run-frames run) start))))

(defun window-run-row-layout-p (data width fields)
  "Only the common trailing NULLs can be omitted from a packed window run."
  (and (simple-vector-p data) (= width (length data))
       (loop for i from fields below width always (eq +null+ (aref data i)))))

(defun make-integer-window-run (item order budget prefix)
  "Store decorated integer rows without a recursive frame per input.
Window keys are already evaluated. Keep one or two radix columns and
a flat array of row values, omitting only the shared trailing NULLs.
The sequence is implicit in append order. Reject a layout change before
advancing the count so ordinary sorting can resume with the same item."
  (let* ((pair (query-sort-item-row item))
         (row (and (consp pair) (cdr pair)))
         (presence (query-sort-item-with-metadata-presence item))
         (keys (length order)))
    (unless (and (simple-vector-p row) (simple-vector-p (car pair))
                 (= keys (length (car pair))) (null (query-sort-item-keys item))
                 (null (query-sort-item-with-metadata-origins item))
                 (or (null presence)
                     (and (simple-vector-p presence) (= 1 (length presence))
                          (typep (aref presence 0) 'fixnum))))
      (return-from make-integer-window-run nil))
    (let* ((width (length row))
           (fields (1+ (or (position +null+ row :test-not #'eq :from-end t) -1)))
           (stride (* 4 (+ keys fields)))
           (capacity (floor (- budget +compact-sort-run-fixed-bytes+)
                            (+ stride +compact-sort-run-permutation-entry-bytes+))))
      ;; A nullable column can look like padding in a single row. Check
      ;; the buffered rows before reserving arrays sized from work_mem.
      (flet ((fits-p (data)
               (and (window-run-row-layout-p data width fields)
                    (loop for i below fields always (typep (aref data i) '(signed-byte 32))))))
        (unless (and (plusp capacity) (fits-p row)
                     (loop for old in prefix
                           do (check-for-interrupts)
                           always (let ((saved (query-sort-item-row old)))
                                    (and (consp saved) (fits-p (cdr saved))))))
          (return-from make-integer-window-run nil)))
      (let* ((values (make-array (* capacity fields) :element-type '(signed-byte 32)))
             (first-key (make-array capacity :element-type '(signed-byte 32)))
             (second-key (when (= keys 2) (make-array capacity :element-type '(signed-byte 32))))
             (base 0)
             (saved-presence (when presence (copy-seq presence))))
        (labels ((pack (next index)
                   (when (= index capacity) (return-from pack :full))
                   (let* ((pair (query-sort-item-row next))
                          (key (car pair))
                          (data (cdr pair))
                          (sequence (query-sort-item-sequence next))
                          (offset (* index fields)))
                     (unless (and (simple-vector-p key) (= keys (length key))
                                  (window-run-row-layout-p data width fields)
                                  (null (query-sort-item-keys next))
                                  (null (query-sort-item-with-metadata-origins next))
                                  (equalp saved-presence (query-sort-item-with-metadata-presence next))
                                  (or (zerop index) (= sequence (+ base index)))
                                  (every (lambda (k) (typep k '(signed-byte 32))) key))
                       (return-from pack :unsupported))
                     (dotimes (i fields)
                       (let ((value (aref data i)))
                         (unless (typep value '(signed-byte 32)) (return-from pack :unsupported))
                         (setf (aref values (+ offset i)) value)))
                     (when (zerop index) (setf base sequence))
                     (setf (aref first-key index) (aref key 0))
                     (when second-key (setf (aref second-key index) (aref key 1)))
                     :accepted))
                 (unpack (index &optional envelope private-p)
                   ;; Only synchronous writers and read-only readers retain private buffers.
                   (let* ((item (or envelope (make-query-sort-item-with-metadata 0 nil nil nil nil)))
                          (reuse (and private-p envelope))
                          (pair (if reuse (query-sort-item-row item)
                                    (cons (make-array keys) (make-array width :initial-element +null+))))
                          (key (car pair))
                          (data (cdr pair)))
                     (setf (aref key 0) (aref first-key index))
                     (when second-key (setf (aref key 1) (aref second-key index)))
                     (dotimes (i fields)
                       (setf (aref data i) (aref values (+ (* index fields) i))))
                     (setf (query-sort-item-sequence item) (+ base index))
                     (unless reuse
                       (setf (query-sort-item-row item) pair
                             (query-sort-item-with-metadata-presence item) (when saved-presence (copy-seq saved-presence))))
                     item)))
          (make-compact-sort-run :leading first-key :trailing second-key
                                 :pack-row #'pack :unpack-row #'unpack))))))

(defun read-compact-sort-run-item (run index &optional envelope private-p)
  (when (compact-sort-run-unpack-row run)
    (return-from read-compact-sort-run-item (funcall (compact-sort-run-unpack-row run) index envelope private-p)))
  (multiple-value-bind (start end) (compact-sort-run-frame-bounds run index)
    (decode-query-sort-spill-item (compact-sort-run-frames run) end nil start)))

(defun compact-sort-run-permutation (run order)
  (let* ((count (compact-sort-run-count run))
         (indices (make-array count :element-type '(unsigned-byte 32)))
         (scratch (make-array count :element-type '(unsigned-byte 32)))
         (buckets (make-array 256 :element-type '(unsigned-byte 32))))
    (do-radix-sort-positions (index count nil)
      (setf (aref indices index) index))
    (radix-sort-integer-pair-indices
     indices scratch buckets (compact-sort-run-leading run) (compact-sort-run-trailing run)
     (order-descending-p (cdar order)) (order-descending-p (cdadr order)))))

(defun flush-compact-sort-run (buffer)
  "Publish a completed compact run with the normal query temp owner."
  (let ((run (query-sort-run-buffer-compact-run buffer))
        (order (query-sort-run-buffer-order buffer))
        (owned nil) (published nil))
    (when (plusp (compact-sort-run-count run))
      (sb-sys:without-interrupts
        (unwind-protect
             (flet ((register (path) (setf owned path)))
               (let ((metadata
                       (sb-sys:allow-with-interrupts
                         (let* ((indices (compact-sort-run-permutation run order))
                                (leading (compact-sort-run-leading run))
                                (unpack (compact-sort-run-unpack-row run))
                                (workspace (when unpack (query-sort-run-spill-workspace buffer)))
                                (used 0) (envelope nil))
                           (with-query-temp-output (path output t #'register)
                             (loop for index across indices
                                   do (check-for-interrupts)
                                      (if unpack
                                          (setf envelope (funcall unpack index envelope t)
                                                used (append-sort-spill-record output path workspace used envelope))
                                          (multiple-value-bind (start end)
                                              (compact-sort-run-frame-bounds run index)
                                            (write-compact-sort-spill-frame
                                             output path (compact-sort-run-frames run) start end))))
                             (when (plusp used)
                               (write-compact-sort-spill-frame output path workspace 0 used))
                             (list path (aref leading (aref indices 0))
                                   (aref leading (aref indices (1- (length indices))))))))))
                 (push metadata (query-sort-run-buffer-runs buffer))
                 (setf published t
                       (compact-sort-run-count run) 0
                       (compact-sort-run-used run) 0
                       (query-sort-run-buffer-bytes buffer) 0)))
          (when (and owned (not published)) (delete-query-temp-file owned)))))))

(defun disable-compact-sort-run (buffer)
  "Fall back without re-evaluating rows or forcing an otherwise unnecessary spill."
  (let ((run (query-sort-run-buffer-compact-run buffer)))
    ;; A prefix that already fills ordinary work_mem can be spilled directly.
    ;; Keep a smaller prefix in memory so fallback also works at zero quota.
    (when (and run (>= (query-sort-run-buffer-bytes buffer)
                       (query-sort-run-buffer-memory-limit buffer)))
      (flush-compact-sort-run buffer))
    (setf (query-sort-run-buffer-compact-key-slots buffer) nil
          (query-sort-run-buffer-compact-run buffer) nil)
    (when run (setf (query-sort-run-buffer-bytes buffer) 0))
    (when (and run (plusp (compact-sort-run-count run)))
      (when (compact-sort-run-unpack-row run)
        (dotimes (index (compact-sort-run-count run))
          (check-for-interrupts)
          (let ((item (read-compact-sort-run-item run index)))
            (offer-query-sort-run-item buffer item (projected-sort-item-charge item))))
        (return-from disable-compact-sort-run nil))
      (let ((frames (compact-sort-run-frames run)))
        (setf (compact-sort-run-leading run) nil
              (compact-sort-run-trailing run) nil
              (compact-sort-run-offsets run) nil)
        (loop for start = 0 then end
              while (< start (compact-sort-run-used run))
              for end = (compact-sort-frame-end frames start)
              do (check-for-interrupts)
                 (let ((item (decode-query-sort-spill-item frames end nil start)))
                   (offer-query-sort-run-item buffer item (projected-sort-item-charge item))))))))

(defun compact-sort-item-keys (item slots key-bytes)
  (let ((row (query-sort-item-row item)))
    (when (and (null (query-sort-item-keys item)) (simple-vector-p row))
      (let ((leading (aref row (first slots)))
            (trailing (aref row (second slots))))
        (when (if (= key-bytes 8)
                  (and (typep leading '(signed-byte 64)) (typep trailing '(signed-byte 64)))
                  (and (typep leading '(signed-byte 32)) (typep trailing '(signed-byte 32))))
          (values leading trailing))))))

(defun start-compact-sort-run (buffer slots budget)
  "Pack the short ordinary prefix without re-evaluating its rows."
  (let* ((key-bytes (query-sort-run-buffer-compact-key-bytes buffer))
         (run (make-compact-sort-run :key-bytes key-bytes)))
    (dolist (item (reverse (query-sort-run-buffer-items buffer)))
      (multiple-value-bind (leading trailing) (compact-sort-item-keys item slots key-bytes)
        (unless (and leading (eq :accepted (stage-compact-sort-run-item buffer run item leading trailing budget)))
          (setf (query-sort-run-buffer-compact-key-slots buffer) nil)
          (return-from start-compact-sort-run nil))))
    (setf (query-sort-run-buffer-items buffer) nil
          (query-sort-run-buffer-compact-run buffer) run)
    run))

(defun make-integer-projection-run (item order budget)
  "Keep projected fixnums and NULLs in flat slots beside the evaluated
ORDER BY keys. The window layout needs row metadata and a fixed suffix
of NULLs. Here any result slot can be NULL. Readers own their row vectors."
  (let* ((row (query-sort-item-row item))
         (width (and (simple-vector-p row) (length row)))
         (keys (length order))
         (capacity (when width
                     (floor (- budget +compact-sort-run-fixed-bytes+)
                            (+ (* 8 width) (* 4 keys) +compact-sort-run-permutation-entry-bytes+)))))
    (unless (and capacity (plusp capacity)
                 (every (lambda (x) (or (typep x 'fixnum) (eq x +null+))) row))
      (return-from make-integer-projection-run nil))
    (let ((data (make-array (* capacity width)))
          (leading (make-array capacity :element-type '(signed-byte 32)))
          (trailing (when (= keys 2) (make-array capacity :element-type '(signed-byte 32))))
          (base 0))
      (labels ((pack (next index)
                 (when (= index capacity) (return-from pack :full))
                 (let ((values (query-sort-item-row next))
                       (key (query-sort-item-keys next))
                       (sequence (query-sort-item-sequence next)))
                   (unless (and (simple-vector-p values) (= width (length values))
                                (simple-vector-p key) (= keys (length key))
                                (every (lambda (x) (typep x '(signed-byte 32))) key)
                                (or (zerop index) (= sequence (+ base index))))
                     (return-from pack :unsupported))
                   (dotimes (i width)
                     (let ((value (svref values i)))
                       (unless (or (typep value 'fixnum) (eq value +null+))
                         (return-from pack :unsupported))
                       (setf (svref data (+ (* index width) i)) value)))
                   (when (zerop index) (setf base sequence))
                   (setf (aref leading index) (svref key 0))
                   (when trailing (setf (aref trailing index) (svref key 1)))
                   :accepted))
               (unpack (index &optional envelope private-p)
                 (let* ((item (or envelope (make-query-sort-item 0 nil nil)))
                        (reuse (and private-p envelope))
                        (key (if reuse (query-sort-item-keys item) (make-array keys)))
                        (values (if reuse (query-sort-item-row item) (make-array width))))
                   (setf (svref key 0) (aref leading index))
                   (when trailing (setf (svref key 1) (aref trailing index)))
                   (replace values data :start2 (* index width))
                   (setf (query-sort-item-sequence item) (+ base index)
                         (query-sort-item-keys item) key
                         (query-sort-item-row item) values)
                   item)))
        (make-compact-sort-run :leading leading :trailing trailing
                               :pack-row #'pack :unpack-row #'unpack)))))

(defun offer-integer-sort-item (buffer item bytes)
  "Switch from the ordinary list when the prefix fills an eighth of work_mem.
Reserve its actual charge during packing. Keep the usual spill file format
for a full run and fall back without evaluating input expressions again."
  (let* ((limit (query-sort-run-buffer-memory-limit buffer))
         (used (query-sort-run-buffer-bytes buffer))
         (run (query-sort-run-buffer-compact-run buffer)))
    (flet ((append-item (current)
             (let* ((count (compact-sort-run-count run))
                    (status (funcall (compact-sort-run-pack-row run) current count)))
               (when (eq status :accepted) (incf (compact-sort-run-count run)))
               status)))
      (unless run
        (when (< used (floor limit 8)) (return-from offer-integer-sort-item nil))
        (let* ((prefix (query-sort-run-buffer-items buffer))
               ;; REVERSE needs a temporary cons per item until the prefix is accepted.
               (budget (- (min limit #x100000000 array-total-size-limit) used bytes (* 16 (length prefix)))))
          (unless (and (plusp budget)
                       (setf run (let ((order (query-sort-run-buffer-order buffer)))
                                   (if (eq (query-sort-run-buffer-compact-key-slots buffer) :window)
                                       (make-integer-window-run item order budget prefix)
                                       (make-integer-projection-run item order budget))))
                       (loop for old in (reverse prefix)
                             do (check-for-interrupts)
                             always (eq :accepted (append-item old))))
            (setf (query-sort-run-buffer-compact-key-slots buffer) nil)
            (return-from offer-integer-sort-item nil)))
        ;; An earlier ordinary spill may have a larger merge reservation.
        (setf (compact-sort-run-item-charge run) bytes
              (query-sort-run-buffer-items buffer) nil
              (query-sort-run-buffer-compact-run buffer) run))
      (let ((status (append-item item)))
        (when (and (eq status :full) (>= used limit))
          (flush-compact-sort-run buffer)
          (setf status (append-item item)))
        (when (eq status :accepted)
          (incf (query-sort-run-buffer-bytes buffer) bytes)
          (return-from offer-integer-sort-item t)))))
  (disable-compact-sort-run buffer)
  nil)

(defun offer-compact-sort-run-item (buffer item bytes)
  (when (member (query-sort-run-buffer-compact-key-slots buffer) '(:window :projection))
    (return-from offer-compact-sort-run-item (offer-integer-sort-item buffer item bytes)))
  (let* ((slots (query-sort-run-buffer-compact-key-slots buffer))
         (limit (query-sort-run-buffer-memory-limit buffer))
         ;; Frame offsets and row indices use unsigned 32-bit arrays.
         (budget (min limit #x100000000 array-total-size-limit))
         (total (+ (query-sort-run-buffer-bytes buffer) bytes))
         (run (query-sort-run-buffer-compact-run buffer)))
    ;; Small groups already sort with a short list and need no arena.
    (unless (or run (>= total 8192))
      (return-from offer-compact-sort-run-item nil))
    (multiple-value-bind (leading trailing) (compact-sort-item-keys item slots (query-sort-run-buffer-compact-key-bytes buffer))
      (when leading
        (unless run
          (setf run (start-compact-sort-run buffer slots budget))
          (unless run (return-from offer-compact-sort-run-item nil)))
        (let ((status (stage-compact-sort-run-item buffer run item leading trailing budget)))
          (when (and (eq status :full) (plusp (compact-sort-run-count run)) (>= total limit))
            (flush-compact-sort-run buffer)
            (setf status (stage-compact-sort-run-item buffer run item leading trailing budget)))
          (when (eq status :accepted)
            (incf (query-sort-run-buffer-bytes buffer) bytes)
            (return-from offer-compact-sort-run-item t))))))
  (disable-compact-sort-run buffer)
  nil)

(defstruct (compact-sort-index (:constructor make-compact-sort-index (run indices)))
  "The immutable permutation of a single resident sort run."
  (run nil :read-only t) (indices nil :read-only t))

(defun compact-sort-index-item (index ordinal &optional scratch private-p)
  "Reuse the envelope and, for private scratch only, its row buffers."
  (read-compact-sort-run-item (compact-sort-index-run index)
                              (aref (compact-sort-index-indices index) ordinal) scratch private-p))

(defun make-compact-sort-run-reader (run order &optional borrow-p)
  "Share the immutable permutation with independent readers."
  (let* ((indices (compact-sort-run-permutation run order))
         (index (make-compact-sort-index run indices))
         (envelope nil)
         (position 0))
    (values
     (make-sql-iterator
      (lambda ()
        (when (< position (length indices))
          (setf envelope (compact-sort-index-item index position envelope borrow-p))
          (incf position)
          (values envelope t))))
     index)))

(defun copy-sort-run-into-arena (items arena)
  ;; Batch allocations to avoid switching arenas for each item.
  (if arena
      (call-in-query-sort-arena arena (lambda () (copy-query-sort-value items)))
      items))

(defun flush-query-sort-run (buffer arena)
  (when (query-sort-run-buffer-items buffer)
    (let ((items (copy-sort-run-into-arena (query-sort-run-buffer-items buffer) arena))
          (spill-buffer (query-sort-run-spill-workspace buffer)))
      (setf (query-sort-run-buffer-items buffer) nil
            (query-sort-run-buffer-bytes buffer) 0)
      (sb-sys:without-interrupts
        ;; The writer enables interrupts during sorting and I/O. Publish its
        ;; result before this scope allows an interrupt to arrive.
        (multiple-value-bind (path start end)
            (sb-sys:allow-with-interrupts
              (write-query-sort-run (nreverse items) (query-sort-run-buffer-order buffer)
                                    spill-buffer))
          (push (list path start end) (query-sort-run-buffer-runs buffer)))))
    (reset-query-sort-arena arena)))

(defun offer-query-sort-run-item (buffer item bytes &optional arena)
  "Retain ITEM within BUFFER's byte budget, flushing before it would overflow."
  (let ((limit (query-sort-run-buffer-memory-limit buffer)))
    (setf (query-sort-run-buffer-max-item-bytes buffer)
          (max (query-sort-run-buffer-max-item-bytes buffer) bytes))
    (when (and (query-sort-run-buffer-compact-key-slots buffer)
               (offer-compact-sort-run-item buffer item bytes))
      (return-from offer-query-sort-run-item nil))
    (when (and (query-sort-run-buffer-items buffer)
               (> (+ (query-sort-run-buffer-bytes buffer) bytes) limit))
      (flush-query-sort-run buffer arena))
    (push item (query-sort-run-buffer-items buffer))
    (when (>= (incf (query-sort-run-buffer-bytes buffer) bytes) limit)
      (flush-query-sort-run buffer arena))))

(declaim (inline offer-projected-sort-item))

(defun offer-projected-sort-item (buffer item)
  "Use the existing logical charge only when the integer packer accepts ITEM.
The prefix established fixed vector lengths, presence and padding. Subsequent
slots contain only immediate integers or NULL, so the ordinary charge stays
constant even after a flush. Rejection restores ordinary rows before sizing
the rejected item, which can retain arbitrary values."
  (let* ((run (query-sort-run-buffer-compact-run buffer))
         (charge (and run (compact-sort-run-item-charge run))))
    (unless (and charge (<= #x7fffffff most-positive-fixnum)
                 (offer-integer-sort-item buffer item charge))
      (offer-query-sort-run-item buffer item (projected-sort-item-charge item)))))

(defun close-query-sort-run-buffer (buffer)
  "Release the run files still owned by BUFFER."
  (dolist (run (query-sort-run-buffer-runs buffer))
    (delete-query-temp-file (first run)))
  (setf (query-sort-run-buffer-runs buffer) nil
        (query-sort-run-buffer-items buffer) nil
        (query-sort-run-buffer-spill-buffer buffer) nil
        (query-sort-run-buffer-compact-run buffer) nil
        (query-sort-run-buffer-bytes buffer) 0))

(defun take-resident-sort-run (buffer)
  "Keep the last ordinary run only when the final merge fits in memory.
Allow for the shared decode buffer and a decoded item per file. A merge
that would need another pass must first write the remaining rows."
  (let ((items (query-sort-run-buffer-items buffer))
        (files (length (query-sort-run-buffer-runs buffer))))
    (when (and items (< files +query-sort-merge-fan-in+)
               (<= (+ (query-sort-run-buffer-bytes buffer)
                      +query-sort-spill-buffer-size+
                      (* files (query-sort-run-buffer-max-item-bytes buffer)))
                   (query-sort-run-buffer-memory-limit buffer)))
      (setf (query-sort-run-buffer-items buffer) nil)
      (sort-query-items (nreverse items) (query-sort-run-buffer-order buffer)))))

(defun finish-query-sort-run-buffer (buffer &optional arena top-n-p publish reuse-mode borrow-p)
  "Return the sorted iterator and method, transferring buffered items to the reader."
  (let ((order (query-sort-run-buffer-order buffer))
        (compact (query-sort-run-buffer-compact-run buffer)))
    (when compact
      (if (query-sort-run-buffer-runs buffer)
          (flush-compact-sort-run buffer)
          (multiple-value-bind (reader index) (make-compact-sort-run-reader compact order borrow-p)
            (setf (query-sort-run-buffer-compact-run buffer) nil
                  (query-sort-run-buffer-compact-key-slots buffer) nil
                  (query-sort-run-buffer-spill-buffer buffer) nil)
            (return-from finish-query-sort-run-buffer (values reader :in-memory nil index))))
      (setf (query-sort-run-buffer-compact-run buffer) nil
            (query-sort-run-buffer-compact-key-slots buffer) nil))
    (cond
      ((query-sort-run-buffer-runs buffer)
       (let ((resident (unless (or arena top-n-p) (take-resident-sort-run buffer))))
         (unless resident (flush-query-sort-run buffer arena))
         (setf (query-sort-run-buffer-spill-buffer buffer) nil)
         (flet ((handoff (reader)
                  (when publish (funcall publish reader))
                  (setf (query-sort-run-buffer-runs buffer) nil)))
           (open-query-sort-runs (reverse (query-sort-run-buffer-runs buffer)) order
                                 (query-sort-run-buffer-memory-limit buffer)
                                 (query-sort-run-buffer-max-item-bytes buffer)
                                 #'handoff reuse-mode resident))))
      (t
       (let ((items (query-sort-run-buffer-items buffer)))
         (unless top-n-p (setf items (copy-sort-run-into-arena items arena)))
         (setf (query-sort-run-buffer-items buffer) nil
               (query-sort-run-buffer-spill-buffer buffer) nil)
         (setf items (sort-query-items (nreverse items) order))
         (when arena (setf items (copy-query-sort-value items)))
         (values (make-sql-iterator (lambda () (when items (values (pop items) t))))
                 (if top-n-p :top-n-heap :in-memory)
                 (unless top-n-p items)))))))

(defun missing-scalar-sort-collation-p (type collation)
  (and (eql collation 0)
       (plusp (sql-type-collation-oid type))
       (not (sql-array-element-type type))))

(defun check-query-sort-collations (order)
  (dolist (item order)
    (let ((key (car item)))
      (when (missing-scalar-sort-collation-p (expr-type key) (expr-collation key))
        (report-indeterminate-comparison-collation "<")))))

(defun projected-sort-keys-p (order)
  "True when every key can be read from the projected vector alone."
  (every (lambda (entry) (eq (caar entry) :sort-output)) order))

(defun expand-window-scalar-key (item scratch)
  "Present a scalar RANGE key as an ordinary window item until the next pull.
Only the ordered collector and read-only partition readers can reuse storage."
  (let ((pair (or scratch (cons (vector nil) nil))))
    (setf (svref (car pair) 0) (car item)
          (cdr pair) (cdr item))
    pair))

(defun collect-ordered-window-rows (input order memory-limit consume)
  "Recognize a complete ordered window run before building sort records.
Keep replay entries with their source presence. As in OFFER-INTEGER-SORT-ITEM,
stop at one eighth of work_mem so the ordinary collector can take over
before packing or spilling. Compare only integer and NULL keys here to
avoid raising ordering errors ahead of later input expressions.
On fallback, transfer the prefix in arrival order without reevaluating it."
  (let ((entries nil)
        (budget (floor memory-limit 8))
        (scalar-row nil)
        (item (make-query-sort-item-with-metadata 0 nil nil nil nil)))
    (flet ((offer (row)
             (let* ((key (car row))
                    (scalar-p (not (vectorp key))))
               ;; Charge the ordinary layout so fallback retains its headroom.
               (when scalar-p
                 (setf scalar-row (expand-window-scalar-key row scalar-row)))
               (setf (query-sort-item-row item) (if scalar-p scalar-row row)
                     (query-sort-item-with-metadata-presence item) *query-row-presence*)
               (when (or (minusp (decf budget (projected-sort-item-charge item)))
                         (if scalar-p
                             (and entries (minusp (order-key-compare key (caaar entries) (cdar order))))
                             (or (not (every (lambda (k) (or (integerp k) (eq k +null+))) key))
                                 (and entries (row-less-p row (caar entries) order)))))
                 (loop for (saved . presence) in (nreverse entries)
                       do (check-for-interrupts)
                          (let ((*query-row-presence* presence))
                            (funcall consume saved)))
                 (funcall consume row)
                 (return-from offer :stop)))
             (push (cons row *query-row-presence*) entries)
             nil))
      (unless (eq :stop (map-sql-iterator input #'offer))
        (values (nreverse entries) t)))))

(defun collect-ordered-projections (input order memory-limit buffer)
  "Keep only the evaluated key and projection while the input stays monotone.
The first unequal pair determines the direction. On a reverse run the
stack already has the desired key order, but each tie group is backwards.
As for ordered windows, reserve seven eighths of work_mem for fallback.
Replay the prefix into BUFFER on rejection and return its row count so
subsequent ties retain their original positions. Only a single forward
reader may borrow the reusable sort item."
  (let* ((expression (caar order))
         (keys (unless (projected-sort-keys-p order) (vector nil)))
         (item (make-query-sort-item 0 keys nil))
         (budget (floor memory-limit 8))
         (direction nil)
         (entries nil)
         (sequence 0))
    (labels ((fill-item (key projection)
               (when keys (setf (aref keys 0) key))
               (setf (query-sort-item-row item) projection))
             (changes-direction-p (key previous)
               (let ((comparison (order-key-compare key previous (cdar order) expression)))
                 (case direction
                   (:forward (minusp comparison))
                   (:backward (plusp comparison))
                   (otherwise
                    (unless (zerop comparison)
                      (setf direction (if (minusp comparison) :backward :forward)))
                    nil))))
             (offer (row)
               (let ((key (select-order-value expression row))
                     (projection (if (consp row) (car row) row)))
                 (fill-item key projection)
                 (let ((previous (caar entries)))
                   (push (cons key projection) entries)
                   (when (or (minusp (decf budget (projected-sort-item-charge item)))
                             (not (or (integerp key) (eq key +null+)))
                             (and (cdr entries) (changes-direction-p key previous)))
                     (loop for (saved . projected) in (nreverse entries)
                           do (check-for-interrupts)
                              (let ((record (make-query-sort-item sequence (when keys (vector saved)) projected)))
                                (offer-projected-sort-item buffer record)
                                (incf sequence)))
                     (return-from offer :stop))))
               nil)
             (pull ()
               (when entries
                 (let ((entry (pop entries)))
                   (fill-item (car entry) (cdr entry)))
                 (setf (query-sort-item-sequence item) sequence)
                 (incf sequence)
                 (values item t))))
      (cond ((eq :stop (map-sql-iterator input #'offer)) (values nil sequence))
            ((eq direction :backward)
             (let ((pending entries)
                   (remaining (length entries)))
               (setf entries nil)
               (make-sql-iterator
                (lambda ()
                  (when (and (null entries) pending)
                    ;; Relink equal keys into arrival order. The number of
                    ;; rows left below this group is its first input ordinal.
                    (loop with key = (caar pending)
                          while (and pending (eql key (caar pending)))
                          do (check-for-interrupts)
                             (let ((cell pending))
                               (setf pending (cdr cell) (cdr cell) entries entries cell))
                             (decf remaining))
                    (setf sequence remaining))
                  (pull)))))
            (t (setf entries (nreverse entries))
               (make-sql-iterator #'pull))))))

(defun prepare-select-sort (input order arena limit projected-only-p scratch memory-limit &optional publish reuse-envelope-p source indexed-window-p)
  "Consume INPUT and return an iterator over sorted items.
The second value names the method selected for this invocation.
A third value supplies the resident list for a second forward cursor when available.
For indexed windows the fourth value can instead hold a packed index or
an ordered list of replay entries. The latter replaces sequential output.
LIMIT bounds the initial top-N collector. If it exceeds the memory budget,
its retained items become sorted runs and the reader enforces the final limit.
PROJECTED-ONLY-P stores projected values without row metadata. The caller owns
the temporary-file scope for the lifetime of the result and must close the
iterator. In-memory arena items are copied out before the arena is destroyed."
  (check-query-sort-collations order)
  (let* ((sequence 0)
         (window-item nil)
         (key-count (length order))
         (window-p (member reuse-envelope-p '(:window :borrow-window)))
         (single-order-key (and (null (cdr order)) (caar order)))
         ;; Both row layouts retain the projection through merge and spill.
         ;; Keep a separate vector only when the order includes computed keys.
         (projected-keys-p (projected-sort-keys-p order))
         (memory-limit (max 1 (or memory-limit (effective-query-work-memory-bytes))))
         (buffer (make-query-sort-run-buffer
                  :order order :memory-limit memory-limit
                  :compact-key-slots
                  (when (and reuse-envelope-p (not (or limit arena *datum-origin-capture*))
                             (<= 1 (length order) 2))
                    (cond ((and window-p (not projected-only-p)
                                projected-keys-p
                                (loop for entry in order for i from 1 always (eql i (second (car entry)))))
                           :window)
                          ((and projected-only-p (not projected-keys-p)
                                (every (lambda (entry) (member (expr-type (car entry)) '(:int2 :int4 :int8))) order))
                           :projection)))))
         (item-size-bound (and (cdr scratch) (top-n-key-cutoff-item-size-bound (cdr scratch))))
         (retain (if projected-only-p #'projected-top-n-item #'top-n-spill-item))
         (top-n (when limit
                  (make-select-top-n-collector
                   limit order
                   (unless (and item-size-bound (< (* limit item-size-bound) memory-limit))
                     (if projected-only-p #'projected-top-n-item-size #'top-n-spill-item-size))
                   projected-only-p))))
    (labels ((make-item (row)
               (let ((sequence-number sequence)
                     (keys (unless projected-keys-p
                             (fill-sort-keys (make-array key-count) order row))))
                 (incf sequence)
                 (if projected-only-p
                     (make-query-sort-item sequence-number keys (if (consp row) (car row) row))
                     (make-query-sort-item-with-metadata
                      sequence-number keys (if (consp row) row (cons row row))
                      (and *datum-origin-capture* (datum-origins-for-spill *query-row-origins*))
                      *query-row-presence*))))
             (consume (row)
               ;; Materialize a scalar window key before ordinary sorting or spill.
               (when (and window-p (not (vectorp (car row))))
                 (setf (car row) (vector (car row))))
               (if top-n
                   (progn
                     (offer-select-top-n-row top-n row scratch)
                     (when (>= (select-top-n-collector-bytes top-n) memory-limit)
                       ;; Transfer evaluated keys and tie breakers for the surviving rows.
                       (let ((heap (select-top-n-collector-heap top-n)))
                         (when (cdr scratch) (setf (top-n-key-cutoff-value (cdr scratch)) nil))
                         (setf sequence (select-top-n-collector-next-sequence top-n)
                               top-n nil)
                         (loop for item across heap
                               do (offer-query-sort-run-item buffer (funcall retain item)
                                                             (select-top-n-item-bytes item) arena)))))
                   (let ((item (if window-item
                                   (progn
                                     (setf (query-sort-item-sequence window-item) sequence
                                           (query-sort-item-row window-item) row
                                           (query-sort-item-with-metadata-presence window-item) *query-row-presence*)
                                     (incf sequence)
                                     window-item)
                                   (make-item (if (and scratch (eq row (car scratch))) (copy-seq row) row)))))
                     (if (or arena limit)
                         (offer-query-sort-run-item buffer item (query-spill-record-size item) arena)
                         (offer-projected-sort-item buffer item))
                     ;; A packed run copied the fields. Fallback retained ITEM.
                     (when window-p
                       (setf window-item (and (query-sort-run-buffer-compact-run buffer) item)))))
               nil))
      (unwind-protect
           (progn
             (when (and (eq reuse-envelope-p :projection) projected-only-p
                        (not (or limit source scratch arena *datum-origin-capture*))
                        single-order-key (member (first single-order-key) '(:col :sort-output))
                        (member (expr-type single-order-key) '(:int2 :int4 :int8)))
               (multiple-value-bind (reader count)
                   (collect-ordered-projections input order memory-limit buffer)
                 (when reader (return-from prepare-select-sort (values reader :in-memory)))
                 (setf sequence count)))
             (when (and indexed-window-p window-p projected-keys-p
                        (not (or limit source arena projected-only-p *datum-origin-capture*)))
               (multiple-value-bind (entries complete-p)
                   (collect-ordered-window-rows input order memory-limit #'consume)
                 (when complete-p
                   ;; Partition readers take the complete index on the first pull.
                   (return-from prepare-select-sort
                     (values (make-sql-iterator (constantly nil)) :in-memory nil entries)))))
             (if source (funcall source #'consume) (map-sql-iterator input #'consume))
             (when top-n
               (setf (query-sort-run-buffer-items buffer)
                     (map 'list retain (select-top-n-collector-heap top-n))))
             (finish-query-sort-run-buffer buffer arena top-n publish (and reuse-envelope-p :envelope)
                                           (eq reuse-envelope-p :borrow-window)))
        (close-query-sort-run-buffer buffer)))))
