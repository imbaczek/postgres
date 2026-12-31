;;;; Accept rows, spill under pressure and publish a sorted reader.

(in-package #:pg)

(defun copy-sort-run-into-arena (items arena)
  ;; Batch allocations to avoid switching arenas for each item.
  (if arena
      (call-in-query-sort-arena arena (lambda () (copy-query-datum items)))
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
         (when arena (setf items (copy-query-datum items)))
         (values (make-sql-iterator (lambda () (when items (values (pop items) t))))
                 (if top-n-p :top-n-heap :in-memory)
                 (unless top-n-p items)))))))
