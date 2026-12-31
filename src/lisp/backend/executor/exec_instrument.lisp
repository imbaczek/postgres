;;;; Inclusive timing, resources and cardinality for streaming and blocking plan inputs.

(in-package #:pg)

(defmacro with-plan-resource-target ((metadata usage) &body body)
  "Keep inclusive counters for this pull, including on nonlocal exit.
The dynamic binding follows nested pulls without allocating per row."
  (let ((node (gensym)) (target (gensym)) (targets (gensym)))
    `(let* ((,node ,metadata)
            (,target (or (plan-node-metadata-resources ,node)
                         (setf (plan-node-metadata-resources ,node)
                               (make-statement-resource-usage))))
            (,targets (list* ,usage ,target *plan-resource-targets*)))
       (declare (dynamic-extent ,targets))
       (let ((*plan-resource-targets* ,targets)) ,@body))))

(declaim (inline active-plan-metadata active-node-metadata))

(defun active-plan-metadata ()
  (and *query-plan-instrumentation-p* *active-query-plan*
       (query-plan-metadata *active-query-plan*)))

(defun active-node-metadata (node)
  "Capture a node's counters in the owning plan before running a child plan."
  (let ((map (active-plan-metadata)))
    (when map (gethash node map))))

(defun ensure-hash-join-stats (metadata)
  (when metadata
    (or (plan-node-metadata-hash-join-stats metadata)
        (setf (plan-node-metadata-hash-join-stats metadata) (make-hash-join-stats)))))

(defun reset-query-plan-instrumentation (metadata-map)
  (maphash (lambda (node metadata)
             (declare (ignore node))
             (setf (plan-node-metadata-actual-row-count metadata) 0
                   (plan-node-metadata-filtered-row-count metadata) 0
                   (plan-node-metadata-resources metadata) nil
                   (plan-node-metadata-sort-methods metadata) nil
                   (plan-node-metadata-hash-join-stats metadata) nil
                   (plan-node-metadata-bitmap-stats metadata) nil
                   (plan-node-metadata-index-only-stats metadata) nil
                   (plan-node-metadata-actual-loops metadata) 0
                   (plan-node-metadata-actual-startup-time-ticks metadata) 0
                   (plan-node-metadata-actual-total-time-ticks metadata) 0))
           metadata-map)
  (values))

(defun reset-query-plan-tree-instrumentation (plan &optional (seen (make-hash-table :test #'eq)))
  (unless (gethash plan seen)
    (setf (gethash plan seen) t)
    (reset-query-plan-instrumentation (query-plan-metadata plan))
    (dolist (reference (query-plan-cte-reference-plans plan))
      (reset-query-plan-tree-instrumentation reference seen))
    (dolist (definition (query-plan-cte-definitions plan))
      (reset-query-plan-tree-instrumentation (sql-cte-plan definition) seen))
    (dolist (descriptor (query-plan-expression-subplans plan))
      (reset-query-plan-tree-instrumentation (sql-subplan-plan descriptor) seen))))
(declaim (inline plan-counter-sum))

(defun plan-counter-sum (total delta)
  "Plain INCF emits generic arithmetic for unbounded counters on each pull.
Inline the common addition, retaining exact arithmetic on overflow and
keeping the fallback out of line so SBCL preserves that specialization."
  (if (and (typep total 'fixnum) (typep delta 'fixnum))
      (+ total delta)
      (locally (declare (notinline +)) (+ total delta))))

(define-modify-macro incf-plan-counter (&optional (delta 1)) plan-counter-sum)

(declaim (inline record-plan-pull-time measure-blocking-plan-operation))
(defun record-plan-pull-time (metadata started first-p)
  "Charge the first pull to startup even when it finds no rows."
  (let ((elapsed (- (funcall *statement-observation-clock*) started)))
    (incf-plan-counter (plan-node-metadata-actual-total-time-ticks metadata) elapsed)
    (when first-p
      (incf-plan-counter (plan-node-metadata-actual-startup-time-ticks metadata) elapsed))))

(defun measure-blocking-plan-operation (metadata operation)
  "Account a whole blocking operation as one pull, including on failure."
  (declare (type plan-node-metadata metadata) (dynamic-extent operation))
  (let ((started (when (eq *query-plan-instrumentation-p* t)
                   (funcall *statement-observation-clock*))))
    (incf-plan-counter (plan-node-metadata-actual-loops metadata))
    (unwind-protect
         (if *statement-resource-usage*
             (with-plan-resource-target (metadata *statement-resource-usage*) (funcall operation))
             (funcall operation))
      (when started (record-plan-pull-time metadata started t)))))

(defun bitmap-input-observer (metadata-map)
  "Count candidates for a bitmap scan and zero rows for Boolean map operations."
  (declare (optimize (speed 3)) (type hash-table metadata-map))
  (lambda (node collect)
    (if *query-plan-instrumentation-p*
        (let ((metadata (gethash node metadata-map)))
          (flet ((scan () (incf-plan-counter (plan-node-metadata-actual-row-count metadata) (funcall collect))))
            (declare (inline scan))
            (measure-blocking-plan-operation metadata #'scan)))
        (funcall collect))))

(defun instrument-physical-plan-iterator (node input)
  "Count and time pulls from INPUT when execution instrumentation is enabled."
  (declare (optimize (speed 3)))
  (let ((metadata (active-node-metadata node))
        (started-p nil))
    (unless metadata (return-from instrument-physical-plan-iterator input))
    (flet ((pull ()
             ;; The caller has already polled before entering this wrapper.
             (multiple-value-bind (row present origins toast-context presence)
                 (sql-iterator-next-after-poll input)
               (when (and *query-plan-instrumentation-p* present)
                 (incf-plan-counter (plan-node-metadata-actual-row-count metadata)))
               (values row present origins toast-context presence))))
      (declare (inline pull))
      (make-sql-iterator
       (lambda ()
         (let* ((mode *query-plan-instrumentation-p*)
                (started (when (eq mode t) (funcall *statement-observation-clock*)))
                (first-p (not started-p))
                (usage (and mode *statement-resource-usage*)))
           (when (and mode first-p)
             (incf-plan-counter (plan-node-metadata-actual-loops metadata))
             (setf started-p t))
           (flet ((measure ()
                    (if usage (with-plan-resource-target (metadata usage) (pull)) (pull))))
             (declare (inline measure))
             (if started
                 (unwind-protect (measure)
                   (record-plan-pull-time metadata started first-p))
                 (measure)))))
       (lambda () (close-sql-iterator input))))))

(defun make-plan-node-cardinality-observer (metadata)
  "Count fused work without creating an iterator or looking up the node again."
  (when metadata
    (lambda (operation)
      (check-for-interrupts)
      (if *query-plan-instrumentation-p*
          (multiple-value-bind (result rows) (measure-blocking-plan-operation metadata operation)
            (incf-plan-counter (plan-node-metadata-actual-row-count metadata) rows)
            (values result rows))
          (funcall operation)))))
