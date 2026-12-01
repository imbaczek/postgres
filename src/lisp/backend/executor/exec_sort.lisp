;;;; exec_sort.lisp -- External sort runs, bounded top-N, and sort memory.

(in-package #:pg)

(defun query-sort-item-key (item entry position)
  "Get the evaluated key, or a projected output slot when keys were omitted."
  (let ((keys (query-sort-item-keys item)))
    (if keys
        (aref keys position)
        (aref (query-sort-item-row item) (1- (second (car entry)))))))

(defun select-sort-item-less-p (left right order)
  (loop for entry in order
        for position from 0
        for comparison =
                       (order-key-compare (query-sort-item-key left entry position)
                                          (query-sort-item-key right entry position)
                                          (cdr entry))
        unless (zerop comparison) return (minusp comparison)
          finally (return (< (query-sort-item-sequence left) (query-sort-item-sequence right)))))

(defun write-query-sort-run (items order)
  "Write a stable sorted run and return its path and leading key bounds.
Bounds are fixnums when available, so they remain valid after arena reset."
  (let ((sorted (stable-sort items
                             (lambda (left right)
                               (select-sort-item-less-p left right order))))
        (last-item nil))
    (with-query-temp-output (pathname output t)
      (let ((buffer (make-query-sort-spill-buffer)))
        (dolist (item sorted)
          (write-query-sort-spill-item output pathname buffer item)
          (setf last-item item)))
      ;; Only keep immediate scalar bounds, even when the run lives in an arena.
      (let ((start (and order sorted (query-sort-item-key (first sorted) (first order) 0)))
            (end (and order last-item (query-sort-item-key last-item (first order) 0))))
        (values pathname (and (typep start 'fixnum) start) (and (typep end 'fixnum) end))))))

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

(defun make-query-sort-merge-iterator (runs order &key delete-runs-p)
  "Pull stable sort items from runs, keeping one decoded item per input.
The iterator closes its input streams. DELETE-RUNS-P also removes the run files
when the reader closes, including after an early stop."
  (let ((heap (make-array (length runs)))
        (streams nil)
        (count 0)
        (initialized nil))
    (labels ((less-p (left right)
               (select-sort-item-less-p (car left) (car right) order))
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
             (initialize ()
               (dolist (path runs)
                 (let ((input (sb-sys:without-interrupts
                                (let ((stream (open-query-temp-input path t)))
                                  (push stream streams)
                                  stream)))
                       (buffer (make-query-sort-spill-buffer)))
                   (let ((item (read-query-sort-spill-item input buffer)))
                     (unless (eq item +query-spill-eof+)
                       (setf (aref heap count) (list item input buffer))
                       (incf count)))))
               (loop for position downfrom (1- (floor count 2)) to 0
                     do (sift-down position))
               (setf initialized t))
             (advance ()
               (when (plusp count)
                 (let* ((entry (aref heap 0))
                        (next (read-query-sort-spill-item (second entry) (third entry))))
                   (if (eq next +query-spill-eof+)
                       (progn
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
       (lambda ()
         (dolist (stream streams)
           (finish-query-temp-stream stream nil))
         (when delete-runs-p
           (dolist (path runs) (delete-query-temp-file path))))))))

(defun make-disjoint-query-sort-iterator (runs)
  "Pull strictly ordered runs, reclaiming each file before opening the next."
  (let ((input nil)
        (path nil)
        (buffer (make-query-sort-spill-buffer)))
    (make-sql-iterator
     (lambda ()
       (loop
         (unless input
           (unless runs (return))
           (sb-sys:without-interrupts
             (setf path (first (pop runs))
                   input (open-query-temp-input path t))))
         (let ((item (read-query-sort-spill-item input buffer)))
           (unless (eq item +query-spill-eof+)
             (return (values item t))))
         (finish-query-temp-stream input t)
         (delete-query-temp-file path)
         (setf input nil path nil)))
     (lambda ()
       (unwind-protect (finish-query-temp-stream input nil)
         (when path (delete-query-temp-file path))
         (dolist (run runs) (delete-query-temp-file (first run))))))))

(defun stream-query-sort-runs (runs order callback)
  (let ((iterator (make-query-sort-merge-iterator runs order)))
    (unwind-protect (map-sql-iterator iterator callback)
      (close-sql-iterator iterator))))

(defun merge-query-sort-runs (runs order)
  "Write one owned merged run before deleting its inputs.
The surrounding temporary-file scope owns all paths on an error or interrupt."
  (let ((merged
          (with-query-temp-output (pathname output t)
            (let ((buffer (make-query-sort-spill-buffer)))
              (stream-query-sort-runs
               runs order
               (lambda (item)
                 (write-query-sort-spill-item output pathname buffer item)
                 nil)))
            pathname)))
    (dolist (path runs)
      (delete-query-temp-file path))
    merged))

(defun merge-query-sort-run-pass (runs order fan-in)
  (loop while runs
        for group = (loop repeat fan-in
                          while runs collect (pop runs))
        collect (if (endp (cdr group))
                    (car group)
                    (merge-query-sort-runs group order))))

(defun grouping-rows-equal-p (keys left right)
  "Compare grouping keys in LEFT and RIGHT using SQL not-distinct semantics.
Two NULLs match, and one NULL does not. As in C ExecBuildGroupingEqual, visit
the least significant key first and stop at the first unequal key. Record
equality likewise stops at the first unequal field; an error in a later field
is raised only if comparison reaches it."
  (loop for key in (reverse keys)
        for a = (eval-expr key left)
        for b = (eval-expr key right)
        always (if (eq a +null+) (eq b +null+)
                   (and (not (eq b +null+)) (sql-compare "=" a b)))))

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

(defun top-n-fixed-item-size-bound (columns slot)
  "Bound the spill charge for one single-key row from a fixed identity scan."
  (let* ((null-size (load-time-value (query-spill-value-size +null+) t))
         (integer-size (load-time-value (query-spill-value-size #xffffffffffffffff) t))
         (uuid-size (load-time-value
                     (query-spill-value-size (sql-uuid-input "00000000-0000-0000-0000-000000000000")) t))
         (sizes (map 'vector
                     (lambda (column)
                       (case (pg-column-type column)
                         ((:int2 :int4 :int8) (max null-size integer-size))
                         (:uuid (max null-size uuid-size))))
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

(defun prepare-select-sort (input order arena limit projected-only-p &optional scratch)
  "Consume INPUT and return an iterator over sorted items.
The second value names the method selected for this invocation.
LIMIT bounds the initial top-N collector. If it exceeds the memory budget,
its retained items become sorted runs and the reader enforces the final limit.
PROJECTED-ONLY-P stores projected values without row metadata. The caller owns
the temporary-file scope for the lifetime of the result and must close the
iterator. In-memory arena items are copied out before the arena is destroyed."
  (let* ((buffer nil)
         (buffer-bytes 0)
         (max-item-bytes 1)
         (sequence 0)
         (single-order-key (and (null (cdr order)) (caar order)))
         (projected-keys-p (and projected-only-p
                                (every (lambda (entry) (eq (caar entry) :sort-output)) order)))
         (runs nil)
         (memory-limit (max 1 (effective-query-work-memory-bytes)))
         (item-size-bound (and (cdr scratch) (top-n-key-cutoff-item-size-bound (cdr scratch))))
         (top-n (when limit
                  (make-select-top-n-collector
                   limit order
                   (unless (and item-size-bound (< (* limit item-size-bound) memory-limit))
                     #'top-n-spill-item-size)))))
    (labels ((own-run ()
               ;; Batch allocations in the sort arena to avoid switching per item.
               (when arena
                 (setf buffer (call-in-query-sort-arena
                               arena (lambda () (copy-query-sort-value buffer))))))
             (flush-run ()
               (when buffer
                 (own-run)
                 (multiple-value-bind (path start end)
                     (write-query-sort-run (nreverse buffer) order)
                   (push (list path start end) runs))
                 (setf buffer nil buffer-bytes 0)
                 (reset-query-sort-arena arena)))
             (buffer-item (item item-bytes)
               (setf max-item-bytes (max max-item-bytes item-bytes))
               (when (and buffer (> (+ buffer-bytes item-bytes) memory-limit))
                 (flush-run))
               (push item buffer)
               (incf buffer-bytes item-bytes)
               (when (>= buffer-bytes memory-limit)
                 (flush-run)))
             (make-item (row)
               (let ((sequence-number sequence)
                     (keys (unless projected-keys-p
                             (if single-order-key
                                 (vector (select-order-value single-order-key row))
                                 (map 'vector (lambda (entry) (select-order-value (car entry) row)) order)))))
                 (incf sequence)
                 (if projected-only-p
                     (make-query-sort-item sequence-number keys (if (consp row) (car row) row))
                     (make-query-sort-item-with-metadata
                      sequence-number keys (if (consp row) row (cons row row))
                      (and *datum-origin-capture* (datum-origins-for-spill *query-row-origins*))
                      *query-row-presence*))))
             (consume (row)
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
                               do (buffer-item (top-n-spill-item item)
                                               (select-top-n-item-bytes item))))))
                   (let ((item (make-item (if (and scratch (eq row (car scratch))) (copy-seq row) row))))
                     (buffer-item item (query-spill-record-size item))))
               nil))
      (unwind-protect
           (progn
             (map-sql-iterator input #'consume)
             (when top-n
               (setf buffer (map 'list #'top-n-spill-item (select-top-n-collector-heap top-n))))
             (if (null runs)
                 (progn
                   (unless top-n (own-run))
                   (let ((items (stable-sort (nreverse buffer)
                                             (lambda (left right)
                                               (select-sort-item-less-p left right order)))))
                     (when arena (setf items (copy-query-sort-value items)))
                     (values (make-sql-iterator (lambda () (when items (values (pop items) t))))
                             (if top-n :top-n-heap :in-memory))))
                 (progn
                   (flush-run)
                   (let* ((ordered (nreverse runs))
                          (disjoint (disjoint-query-sort-runs ordered (order-descending-p (cdar order)))))
                     (if disjoint
                         (values (make-disjoint-query-sort-iterator disjoint) :external-runs)
                         (let ((paths (mapcar #'first ordered))
                               ;; Allow two inputs even if a single row exceeds work_mem.
                               (fan-in (min +query-sort-merge-fan-in+
                                            (max 2 (floor memory-limit max-item-bytes)))))
                           (loop while (> (length paths) fan-in)
                                 do (setf paths (merge-query-sort-run-pass paths order fan-in)))
                           (values (make-query-sort-merge-iterator paths order :delete-runs-p t)
                                   :external-merge)))))))
        (setf buffer nil)))))
