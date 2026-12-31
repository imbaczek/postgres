;;;; Write sorted runs and merge them with bounded fan-in.

(in-package #:pg)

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
                 ;; Retain a failed unlink for teardown to retry.
                 (when (and path (delete-query-temp-file path))
                   (setf runs (remove path runs :test #'equal :count 1)))))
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
