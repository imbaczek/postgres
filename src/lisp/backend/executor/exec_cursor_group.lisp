;;;; Sort and deduplicate ordered rows, hash batches and set operations.

(in-package #:pg)

(defun make-sorted-distinct-iterator (input keys)
  "Yield the first row of each group from a sorted input.
Copy the previous projected values before the input advances again."
  (let ((previous nil))
    (make-mapping-sql-iterator
     input
     (lambda (row)
       (let ((values (car row)))
         (unless (and previous (grouping-rows-equal-p keys previous values))
           (setf previous (copy-query-sort-value values))
           (values (cons values values) t *query-row-origins*)))))))

(defun make-hash-aggregate-sort-fallback-iterator (path keys count)
  "Reduce adjacent canonical keys from one non-shrinking overflow batch.
The parent owns PATH. This iterator closes its sort and input stream on exit."
  (let* ((stream nil)
         (capture-p *datum-origin-capture*)
         (input
           (make-sql-iterator
            (lambda ()
              (unless stream
                (sb-sys:without-interrupts
                  (setf stream (open-query-temp-input path nil t))))
              (let ((record (query-spill-read-record stream)))
                (unless (eq record +query-spill-eof+)
                  (if capture-p
                      (values (cons nil (first record)) t (datum-origins-from-spill (second record)))
                      (values (cons nil record) t)))))
            (lambda () (finish-query-temp-stream stream nil))))
         (sorted (make-select-sort-iterator input (mapcar (lambda (key) (cons key nil)) keys)))
         (pending nil)
         (pending-key nil)
         (pending-origins nil)
         (done nil))
    (labels ((advance ()
               (multiple-value-bind (row present origins) (sql-iterator-next sorted)
                 (if present
                     (let ((*query-row-origins* origins))
                       (multiple-value-setq (pending pending-key pending-origins)
                         (hash-aggregate-group keys (cdr row)))
                       (unless count (setf pending (cdr row) pending-origins origins)))
                     (setf pending nil done t)))))
      (make-sql-iterator
       (lambda ()
         (unless done
           (unless pending (advance))
           (unless done
             (let ((key pending-key)
                   (group pending)
                   (origins pending-origins)
                   (rows 0))
               (loop do (incf rows) (advance)
                     until (or done (not (equal key pending-key))))
               (if count
                   (values (concatenate 'vector group (make-array count :initial-element rows))
                           t (and capture-p
                                  (concatenate 'vector (or origins #())
                                               (make-array count :initial-element nil))))
                   (values group t origins))))))
       (lambda () (close-sql-iterator sorted))))))

(defun make-hash-aggregate-batch-iterator (source keys count memory-limit depth &key input count-slot)
  "Yield in-memory states before processing overflow partitions one at a time.
The iterator owns the overflow and pending partition files. Closing it early
also closes the active child and input, then removes its remaining files."
  (let ((groups nil)
        (origins nil)
        (spill nil)
        (spill-count 0)
        (partitions nil)
        (child-path nil)
        (child nil)
        (started-p nil))
    (labels ((read-batch (batch-source)
               (multiple-value-setq (groups origins spill spill-count)
                 (prepare-hash-aggregate-batch batch-source keys count memory-limit count-slot)))
             (close-child ()
               (unwind-protect (close-sql-iterator child)
                 (setf child nil)
                 (when child-path
                   (delete-query-temp-file child-path)
                   (setf child-path nil))))
             (process-overflow ()
               (multiple-value-bind (batch-paths fallback-p)
                   (partition-hash-aggregate-overflow spill spill-count keys depth)
                 (cond
                   ((and fallback-p
                         (or count-slot
                             (some (lambda (key) (sql-hash-only-type-p (expr-type key))) keys)))
                    ;; Each pass admits at least one group. Peel in this iterator
                    ;; so equality-only keys need neither sorting nor nested passes.
                    (let ((path spill))
                      (setf spill nil)
                      (unwind-protect
                           (read-batch (lambda (emit) (hash-aggregate-spill-file path emit)))
                        (delete-query-temp-file path))))
                   (fallback-p
                    (setf child (make-hash-aggregate-sort-fallback-iterator spill keys count)
                          child-path spill
                          spill nil))
                   (t
                    (setf partitions batch-paths)
                    (delete-query-temp-file spill)
                    (setf spill nil))))))
      (make-sql-iterator
       (lambda ()
         (unless started-p
           (read-batch source)
           (setf started-p t)
           (close-sql-iterator input))
         (loop
           (when groups
             (let* ((state (pop groups))
                    (group-origins (gethash state origins)))
               (remhash state origins)
               (return (values (hash-aggregate-state-row state) t
                               (when *datum-origin-capture*
                                 (if count
                                     (concatenate 'vector (or group-origins #())
                                                  (make-array count :initial-element nil))
                                     group-origins))))))
           (when spill (process-overflow))
           (unless (or child groups spill)
             (unless partitions (return))
             (let ((path (cdr (pop partitions))))
               (setf child-path path
                     child (make-hash-aggregate-batch-iterator
                            (lambda (emit) (hash-aggregate-spill-file path emit))
                            keys count memory-limit (1+ depth) :count-slot count-slot))))
           (when child
             (multiple-value-bind (row present row-origins) (sql-iterator-next child)
               (when present (return (values row t row-origins))))
             (close-child))))
       (lambda ()
         (unwind-protect
              (unwind-protect (close-child)
                (when spill (delete-query-temp-file spill))
                (hash-aggregate-delete-partitions partitions))
           (close-sql-iterator input)))))))

(defun make-sorted-set-operation-groups (input keys width)
  "Reduce each adjacent group in a bounded sort of the two tagged inputs."
  (let ((sorted (make-select-sort-iterator input (mapcar (lambda (key) (cons key nil)) keys)))
        (pending nil)
        (origins nil))
    (labels ((advance ()
               (multiple-value-bind (row present row-origins) (sql-iterator-next sorted)
                 (setf pending (and present (car row)) origins row-origins))))
      (make-sql-iterator
       (lambda ()
         (unless pending (advance))
         (when pending
           (let ((representative (copy-query-sort-value pending))
                 (group-origins (and origins (copy-seq origins)))
                 (counts (make-array 2 :initial-element 0)))
             (loop do (incf (aref counts (aref pending width)))
                      (advance)
                   while (and pending (grouping-rows-equal-p keys representative pending)))
             (values (concatenate 'vector (subseq representative 0 width) counts) t group-origins))))
       (lambda () (close-sql-iterator sorted))))))

(defun set-operation-output-count (kind left right)
  (ecase kind
    (:intersect (if (and (plusp left) (plusp right)) 1 0))
    (:intersect-all (min left right))
    (:except (if (and (plusp left) (zerop right)) 1 0))
    (:except-all (max 0 (- left right)))))

(defun make-set-operation-iterator (spec input)
  "Emit the set operation's result without materializing repeated output rows."
  (destructuring-bind (kind strategy keys) spec
    (let* ((width (length keys))
           (groups (ecase strategy
                     (:sorted (make-sorted-set-operation-groups input keys width))
                     (:hashed
                      (make-hash-aggregate-batch-iterator
                       (lambda (emit) (map-sql-iterator input (lambda (row) (funcall emit (car row)))))
                       keys 2 (max 1 (effective-query-work-memory-bytes)) 0
                       :input input :count-slot width))))
           (remaining 0)
           (result nil)
           (origins nil))
      (make-sql-iterator
       (lambda ()
         (block next-row
           (loop while (zerop remaining)
                 do (multiple-value-bind (row present row-origins) (sql-iterator-next groups)
                      (unless present (return-from next-row nil))
                      (setf remaining (set-operation-output-count kind (aref row width)
                                                                  (aref row (1+ width))))
                      (when (plusp remaining)
                        (let ((values (subseq row 0 width)))
                          (setf result (cons values values)
                                origins (and row-origins (subseq row-origins 0 width)))))))
           (check-for-interrupts)
           (decf remaining)
           (values result t origins)))
       (lambda () (close-sql-iterator groups))))))

(defun make-hash-aggregate-iterator (input group-keys aggregate-count &key distinct-p)
  "Consume INPUT into hash batches and return one aggregate group per pull."
  (let* ((keys (loop for key in group-keys for slot from 1
                     collect (list :col slot :type (expr-type key) :typmod (expr-typmod key))))
         (source
           (lambda (emit)
             (map-sql-iterator
              input
              (lambda (row)
                (multiple-value-bind (values key origins)
                    (hash-aggregate-group group-keys (if distinct-p (car row) row))
                  (declare (ignore key))
                  (let ((*query-row-origins* origins))
                    (funcall emit (coerce values 'vector))))))))
         (batch (make-hash-aggregate-batch-iterator
                 source keys aggregate-count (max 1 (effective-query-work-memory-bytes)) 0 :input input)))
    (if distinct-p
        (make-mapping-sql-iterator batch (lambda (row) (values (cons row row) t *query-row-origins*)))
        batch)))

(defun make-hash-distinct-iterator (input keys)
  (make-hash-aggregate-iterator input keys 0 :distinct-p t))
