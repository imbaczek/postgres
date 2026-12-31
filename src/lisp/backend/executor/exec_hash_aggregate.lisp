;;;; Hash aggregation, batch accounting and recursive spill partitioning.

(in-package #:pg)

(defparameter +hash-aggregate-max-partition-depth+ 8)

(defun hash-aggregate-group (group-keys environment)
  (let ((values nil) (origins nil))
    (dolist (expr group-keys)
      (multiple-value-bind (value origin)
          (if *datum-origin-capture*
              (eval-expr-with-origin expr environment *query-row-origins*)
              (values (eval-expr expr environment) nil))
        (push value values)
        (push origin origins)))
    (setf values (nreverse values) origins (nreverse origins))
    (values values
            (loop for expr in group-keys for value in values
                  collect (let ((type (expr-type expr)))
                            (when (and (not (eq value +null+))
                                       (plusp (sql-type-collation-oid type))
                                       (zerop (expr-collation expr)))
                              (ereport "42P22"
                                       "could not determine which collation to use for string hashing"
                                       :hint "Use the COLLATE clause to set the collation explicitly."))
                            (sql-group-value-key value type)))
            (and *datum-origin-capture* (coerce origins 'vector)))))

(defun hash-aggregate-state-row (state)
  (if (cdr state) (concatenate 'vector (car state) (cdr state)) (car state)))

(defun hash-aggregate-spill-file (pathname callback)
  "Read spill rows through an owned input stream until EOF or CALLBACK stops."
  (with-query-temp-input (stream pathname nil t)
    (loop for record = (query-spill-read-record stream)
          until (eq record +query-spill-eof+)
          do (check-for-interrupts)
             (let ((*query-row-origins* (and *datum-origin-capture*
                                             (datum-origins-from-spill (second record)))))
               (when (eq (funcall callback (if *datum-origin-capture* (first record) record)) :stop)
                 (return-from hash-aggregate-spill-file :stop)))))
  (values))

(defun hash-aggregate-spill-record (row)
  (if *datum-origin-capture*
      (list row (datum-origins-for-spill *query-row-origins*))
      row))

(defun hash-aggregate-key-hash (key)
  "Hash every part of a canonical grouping key.
SBCL's SXHASH limits cons traversal and can miss the datum within a typed key."
  (let ((hash 2166136261))
    (labels ((mix (value)
               (setf hash (ldb (byte 32 0) (* (logxor hash value) 16777619))))
             (walk (part)
               (loop while (consp part)
                     do (mix 1)
                        (walk (car part))
                        (setf part (cdr part)))
               (mix (ldb (byte 32 0) (sxhash part)))))
      (walk key)
      (logxor hash (ash hash -8) (ash hash -16)))))

(defun hash-aggregate-partition-index (key depth)
  ;; Power-of-two fanout, with fresh hash bits at each spill level.
  (let ((bits (integer-length (1- +hash-aggregate-partition-count+))))
    (ldb (byte bits (* bits (max 0 (1- depth))))
         (hash-aggregate-key-hash key))))

(defun hash-aggregate-partition-spill (pathname group-keys depth)
  "Partition spill rows into owned files and close outputs before returning paths."
  (let ((paths (make-array +hash-aggregate-partition-count+ :initial-element nil))
        (streams (make-array +hash-aggregate-partition-count+ :initial-element nil))
        (counts (make-array +hash-aggregate-partition-count+ :initial-element 0)))
    (declare (type simple-vector paths streams counts))
    (call-with-query-temp-stream-cleanup
     (lambda ()
       (hash-aggregate-spill-file
        pathname
        (lambda (environment)
          (multiple-value-bind (values key) (hash-aggregate-group group-keys environment)
            (declare (ignore values))
            (let* ((partition (hash-aggregate-partition-index key depth))
                   (stream (or (aref streams partition)
                               (multiple-value-bind (path output) (open-query-temp-output nil t)
                                 (setf (aref paths partition) path
                                       (aref streams partition) output)
                                 output))))
              (query-spill-write-record stream (hash-aggregate-spill-record environment))
              (incf (aref counts partition)))))))
     (lambda (normal-p)
       (dotimes (index (length streams))
         (finish-query-temp-stream (aref streams index) normal-p))))
    (loop for index below (length paths)
          for path = (aref paths index)
          when path collect (cons (aref counts index) path))))

(defun hash-aggregate-delete-partitions (partitions)
  (dolist (partition partitions)
    (delete-query-temp-file (cdr partition)))
  (values))

(declaim (inline increment-hash-aggregate-counts))

(defun increment-hash-aggregate-counts (counts count row count-slot)
  (if count-slot
      (incf (aref counts (aref row count-slot)))
      (dotimes (index count) (incf (aref counts index)))))

(defun prepare-hash-aggregate-batch (source group-keys aggregate-count memory-limit &optional count-slot)
  "Consume one batch and return its in-memory groups, origins and overflow file.
SOURCE is exhausted before the first group can be returned. The caller owns any
returned overflow file and processes it after the in-memory groups.
A NIL AGGREGATE-COUNT retains each group's first input vector, including
its payload after the keys. A zero count retains only the grouping values.
COUNT-SLOT selects the counter to increment from a tagged set-operation row."
  (let ((retain-row-p (null aggregate-count))
        (count (or aggregate-count 0))
        (groups (make-hash-table :test #'equal
                                 :hash-function #'hash-aggregate-key-hash))
        (group-order nil)
        (state-origins (make-hash-table :test #'eq))
        (memory-used 0)
        (spill-path nil)
        (spill-stream nil)
        (spill-count 0))
    (labels ((make-state (values origins environment)
               (let ((state (if retain-row-p
                                (cons (copy-query-sort-value environment) nil)
                                (cons (coerce values 'vector)
                                      (make-array count :initial-element 0)))))
                 (push state group-order)
                 (when origins
                   (setf (gethash state state-origins)
                         (if retain-row-p (copy-seq origins) origins)))
                 state))
             (start-spill ()
               (multiple-value-setq (spill-path spill-stream)
                 (open-query-temp-output nil t)))
             (consume (environment)
               (check-for-interrupts)
               (multiple-value-bind (values key origins)
                   (hash-aggregate-group group-keys environment)
                 (when retain-row-p
                   (setf origins (and *datum-origin-capture* *query-row-origins*)))
                 (let ((state (gethash key groups)))
                   (cond
                     (state
                      (increment-hash-aggregate-counts (cdr state) count environment count-slot))
                     ((and spill-stream group-keys)
                      (query-spill-write-record spill-stream (hash-aggregate-spill-record environment))
                      (incf spill-count))
                     (t
                      (let ((entry-size
                              (+ (hash-aggregate-entry-size key values origins)
                                 (if retain-row-p (query-spill-value-size environment) 0))))
                        (when (and group-keys group-order
                                   (> (+ memory-used entry-size) memory-limit))
                          (start-spill))
                        (if spill-stream
                            (progn
                              (query-spill-write-record spill-stream (hash-aggregate-spill-record environment))
                              (incf spill-count))
                            (let ((new-state (make-state values origins environment)))
                              (setf (gethash (if retain-row-p (copy-query-sort-value key) key) groups)
                                    new-state)
                              (incf memory-used entry-size)
                              (increment-hash-aggregate-counts (cdr new-state) count environment count-slot))))))))))
      ;; COUNT(*) without GROUP BY has one state even when the child is empty.
      (unless (or group-keys count-slot)
        (setf (gethash nil groups) (make-state nil nil #())))
      (call-with-query-temp-stream-cleanup
       (lambda () (funcall source #'consume))
       (lambda (normal-p) (finish-query-temp-stream spill-stream normal-p)))
      (values (nreverse group-order) state-origins spill-path spill-count))))

(defun partition-hash-aggregate-overflow (path row-count group-keys depth)
  "Return shrinking partitions or indicate that this file needs a sort fallback."
  (when (>= depth +hash-aggregate-max-partition-depth+)
    (return-from partition-hash-aggregate-overflow (values nil t)))
  (let ((partitions (hash-aggregate-partition-spill path group-keys (1+ depth))))
    (if (some (lambda (partition) (>= (car partition) row-count)) partitions)
        (progn
          (hash-aggregate-delete-partitions partitions)
          (values nil t))
        (values partitions nil))))
