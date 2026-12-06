;;;; exec_sort.lisp -- External sort runs, bounded top-N, and sort memory.

(in-package #:pg)

(declaim (inline query-sort-item-key))

(defun query-sort-item-key (item entry position)
  "Get an evaluated key, a projected slot, or a single ordered-aggregate datum."
  (let ((keys (query-sort-item-keys item)))
    (cond ((eq keys t) (query-sort-item-row item))
          (keys (aref keys position))
          (t (aref (query-sort-item-row item) (1- (second (car entry))))))))

(defun select-sort-item-less-p (left right order)
  (loop for entry in order
        for position from 0
        for comparison =
                       (order-key-compare (query-sort-item-key left entry position)
                                          (query-sort-item-key right entry position)
                                          (cdr entry) (car entry))
        unless (zerop comparison) return (minusp comparison)
          finally (return (< (query-sort-item-sequence left) (query-sort-item-sequence right)))))

(defun write-query-sort-run (items order &optional (buffer (make-query-sort-spill-buffer)))
  "Write a stable sorted run and return its path and leading fixnum bounds."
  (let ((sorted (sb-sys:with-interrupts
                   (stable-sort items
                                (lambda (left right) (select-sort-item-less-p left right order)))))
        (last-item nil)
        (owned nil)
        (complete nil))
    (flet ((register-run (path) (setf owned path)))
      (unwind-protect
           (multiple-value-prog1
               (sb-sys:with-interrupts
                   (with-query-temp-output (pathname output t #'register-run)
                   (dolist (item sorted)
                     (write-query-sort-spill-item output pathname buffer item)
                     (setf last-item item))
                   (let ((start (and order sorted (query-sort-item-key (first sorted) (first order) 0)))
                         (end (and order last-item (query-sort-item-key last-item (first order) 0))))
                     (values pathname (and (typep start 'fixnum) start) (and (typep end 'fixnum) end)))))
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

(defun make-query-sort-merge-iterator (runs order &key delete-runs-p)
  "Pull stable sort items from runs, keeping one decoded item per input.
Each decoded item owns its payload, so the iterator shares one decode buffer.
The iterator closes inputs at EOF and closes any active inputs on teardown.
DELETE-RUNS-P also releases exhausted run files and removes the remaining
runs at teardown, including after an early stop."
  (let ((heap (make-array (length runs)))
        (streams nil)
        (buffer nil)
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
                   (let ((item (read-query-sort-spill-item input buffer)))
                     (if (eq item +query-spill-eof+)
                         (retire-input input)
                         (progn
                           (setf (aref heap count) (cons item input))
                           (incf count))))))
               (loop for position downfrom (1- (floor count 2)) to 0
                     do (sift-down position))
               (setf initialized t))
             (advance ()
               (when (plusp count)
                 (let* ((entry (aref heap 0))
                        (next (read-query-sort-spill-item (cdr entry) buffer)))
                   (if (eq next +query-spill-eof+)
                       (progn
                         (retire-input (cdr entry))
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
     nil
     (lambda ()
       (unwind-protect (finish-query-temp-stream input nil)
         (when path (delete-query-temp-file path))
         (dolist (run runs) (delete-query-temp-file (first run))))))))

(defun stream-query-sort-runs (runs order callback)
  (let ((iterator (make-query-sort-merge-iterator runs order)))
    (unwind-protect (map-sql-iterator iterator callback)
      (close-sql-iterator iterator))))

(defun merge-query-sort-runs (runs order &optional (register-run #'identity))
  "Register the new run before writing it and delete inputs after it closes."
  (let ((merged
          (with-query-temp-output (pathname output t register-run)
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

(defun merge-query-sort-run-pass (runs order fan-in register-run)
  "Reduce RUNS to the final fan-in or by one full pass when more are needed.
Carry runs that do not need merging forward without rewriting their records."
  (let* ((count (length runs))
         (target (max fan-in (ceiling count fan-in)))
         (reductions-left (- count target))
         (merged
           (loop while (plusp reductions-left)
                 for width = (min fan-in (1+ reductions-left))
                 for group = (loop repeat width collect (pop runs))
                 collect (merge-query-sort-runs group order register-run)
                 do (decf reductions-left (1- width)))))
    (nconc merged runs)))

(declaim (inline sql-grouping-value-equal-p))

(defun sql-grouping-value-equal-p (left right)
  "Compare grouping or peer values with SQL NULLs-not-distinct equality."
  (if (or (eq left +null+) (eq right +null+))
      (eq left right)
      (sql-compare "=" left right)))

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

(defun projected-sort-value-charge (value)
  "Estimate storage retained outside the parent slot of a projected sort value.
Complex values keep the generic estimate because their backing storage varies."
  (typecase value
    ((or fixnum null character (eql t)) 0)
    (simple-base-string (+ 32 (length value)))
    (simple-vector
     (+ 24 (* 8 (length value))
        (loop for element across value sum (projected-sort-value-charge element))))
    (otherwise (query-spill-value-size value))))

(defun projected-sort-item-charge (item)
  "Charge the run's list cell and the projected item it retains."
  (+ 16 (projected-sort-value-charge item)))

(defun open-query-sort-runs (runs order memory-limit max-item-bytes publish)
  "Open sorted RUNS and publish their reader before admitting interrupts."
  (let ((disjoint (disjoint-query-sort-runs runs (order-descending-p (cdar order)))))
    (if disjoint
        (sb-sys:without-interrupts
          (let ((reader (make-disjoint-query-sort-iterator disjoint)))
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
                         do (setf paths (merge-query-sort-run-pass paths order fan-in #'register-run)))
                   (sb-sys:without-interrupts
                     (let ((reader (make-query-sort-merge-iterator paths order :delete-runs-p t)))
                       (funcall publish reader)
                       (setf complete t)
                       (values reader :external-merge))))
              (unless complete
                (dolist (path owned) (delete-query-temp-file path)))))))))

(defstruct query-sort-run-buffer
  order memory-limit items (bytes 0) (max-item-bytes 1) runs spill-buffer)

(defun copy-sort-run-into-arena (items arena)
  ;; Batch allocations to avoid switching arenas for each item.
  (if arena
      (call-in-query-sort-arena arena (lambda () (copy-query-sort-value items)))
      items))

(defun flush-query-sort-run (buffer arena)
  (when (query-sort-run-buffer-items buffer)
    (let ((items (copy-sort-run-into-arena (query-sort-run-buffer-items buffer) arena))
          (spill-buffer (or (query-sort-run-buffer-spill-buffer buffer)
                            (setf (query-sort-run-buffer-spill-buffer buffer)
                                  (make-query-sort-spill-buffer)))))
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
    (when (and (query-sort-run-buffer-items buffer)
               (> (+ (query-sort-run-buffer-bytes buffer) bytes) limit))
      (flush-query-sort-run buffer arena))
    (push item (query-sort-run-buffer-items buffer))
    (when (>= (incf (query-sort-run-buffer-bytes buffer) bytes) limit)
      (flush-query-sort-run buffer arena))))

(defun close-query-sort-run-buffer (buffer)
  "Release the run files still owned by BUFFER."
  (dolist (run (query-sort-run-buffer-runs buffer))
    (delete-query-temp-file (first run)))
  (setf (query-sort-run-buffer-runs buffer) nil
        (query-sort-run-buffer-items buffer) nil
        (query-sort-run-buffer-spill-buffer buffer) nil
        (query-sort-run-buffer-bytes buffer) 0))

(defun finish-query-sort-run-buffer (buffer &optional arena top-n-p publish)
  "Return the sorted iterator and method, transferring buffered items to the reader."
  (let ((order (query-sort-run-buffer-order buffer)))
    (cond
      ((query-sort-run-buffer-runs buffer)
       (flush-query-sort-run buffer arena)
        (setf (query-sort-run-buffer-spill-buffer buffer) nil)
       (flet ((handoff (reader)
                (when publish (funcall publish reader))
                (setf (query-sort-run-buffer-runs buffer) nil)))
         (open-query-sort-runs (reverse (query-sort-run-buffer-runs buffer)) order
                               (query-sort-run-buffer-memory-limit buffer)
                               (query-sort-run-buffer-max-item-bytes buffer)
                               #'handoff)))
      (t
       (let ((items (query-sort-run-buffer-items buffer)))
         (unless top-n-p (setf items (copy-sort-run-into-arena items arena)))
         (setf (query-sort-run-buffer-items buffer) nil)
         (setf items (stable-sort (nreverse items)
                                  (lambda (left right) (select-sort-item-less-p left right order))))
         (when arena (setf items (copy-query-sort-value items)))
         (values (make-sql-iterator (lambda () (when items (values (pop items) t))))
                 (if top-n-p :top-n-heap :in-memory)))))))

(defun missing-scalar-sort-collation-p (type collation)
  (and (eql collation 0)
       (plusp (sql-type-collation-oid type))
       (not (sql-array-element-type type))))

(defun check-query-sort-collations (order)
  (dolist (item order)
    (let ((key (car item)))
      (when (missing-scalar-sort-collation-p (expr-type key) (expr-collation key))
        (report-indeterminate-comparison-collation "<")))))

(defun prepare-select-sort (input order arena limit projected-only-p scratch memory-limit &optional publish)
  "Consume INPUT and return an iterator over sorted items.
The second value names the method selected for this invocation.
LIMIT bounds the initial top-N collector. If it exceeds the memory budget,
its retained items become sorted runs and the reader enforces the final limit.
PROJECTED-ONLY-P stores projected values without row metadata. The caller owns
the temporary-file scope for the lifetime of the result and must close the
iterator. In-memory arena items are copied out before the arena is destroyed."
  (check-query-sort-collations order)
  (let* ((sequence 0)
         (single-order-key (and (null (cdr order)) (caar order)))
         (projected-keys-p (and projected-only-p
                                (every (lambda (entry) (eq (caar entry) :sort-output)) order)))
         (memory-limit (max 1 (or memory-limit (effective-query-work-memory-bytes))))
         (buffer (make-query-sort-run-buffer :order order :memory-limit memory-limit))
         (item-size-bound (and (cdr scratch) (top-n-key-cutoff-item-size-bound (cdr scratch))))
         (top-n (when limit
                  (make-select-top-n-collector
                   limit order
                   (unless (and item-size-bound (< (* limit item-size-bound) memory-limit))
                     #'top-n-spill-item-size)))))
    (labels ((make-item (row)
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
                               do (offer-query-sort-run-item buffer (top-n-spill-item item)
                                                             (select-top-n-item-bytes item) arena)))))
                   (let ((item (make-item (if (and scratch (eq row (car scratch))) (copy-seq row) row))))
                     (offer-query-sort-run-item
                      buffer item (if (and projected-only-p (not arena) (null limit))
                                      (projected-sort-item-charge item)
                                      (query-spill-record-size item))
                      arena)))
               nil))
      (unwind-protect
           (progn
             (map-sql-iterator input #'consume)
             (when top-n
               (setf (query-sort-run-buffer-items buffer)
                     (map 'list #'top-n-spill-item (select-top-n-collector-heap top-n))))
             (finish-query-sort-run-buffer buffer arena top-n publish))
        (close-query-sort-run-buffer buffer)))))
