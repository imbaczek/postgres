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

(declaim (inline record-plan-pull-time))
(defun record-plan-pull-time (metadata started first-p)
  "Charge the first pull to startup even when it finds no rows."
  (let ((elapsed (- (funcall *statement-observation-clock*) started)))
    (incf (plan-node-metadata-actual-total-time-ticks metadata) elapsed)
    (when first-p
      (incf (plan-node-metadata-actual-startup-time-ticks metadata) elapsed))))

(defun bitmap-input-observer (metadata-map)
  "Account synchronous producers like pull nodes, with startup covering
the entire collection and zero rows for Boolean map operations."
  (lambda (node collect)
    (let ((metadata (gethash node metadata-map))
          (started (when (eq *query-plan-instrumentation-p* t)
                     (funcall *statement-observation-clock*))))
      (incf (plan-node-metadata-actual-loops metadata))
      (unwind-protect
           (incf (plan-node-metadata-actual-row-count metadata)
                 (if *statement-resource-usage*
                     (with-plan-resource-target (metadata *statement-resource-usage*) (funcall collect))
                     (funcall collect)))
        (when started (record-plan-pull-time metadata started t))))))

(defun instrument-physical-plan-iterator (node input)
  "Count and time pulls from INPUT when execution instrumentation is enabled."
  (unless *query-plan-instrumentation-p*
    (return-from instrument-physical-plan-iterator input))
  (let ((metadata (and *cte-active-plan* (gethash node (query-plan-metadata *cte-active-plan*))))
        (started-p nil))
    (unless metadata (return-from instrument-physical-plan-iterator input))
    (flet ((pull ()
             ;; The caller has already polled before entering this wrapper.
             (multiple-value-bind (row present origins toast-context presence)
                 (sql-iterator-next-after-poll input)
               (when (and *query-plan-instrumentation-p* present)
                 (incf (plan-node-metadata-actual-row-count metadata)))
               (values row present origins toast-context presence))))
      (declare (inline pull))
      (make-sql-iterator
       (lambda ()
         (let* ((mode *query-plan-instrumentation-p*)
                (started (when (eq mode t) (funcall *statement-observation-clock*)))
                (first-p (not started-p))
                (usage (and mode *statement-resource-usage*)))
           (when (and mode first-p)
             (incf (plan-node-metadata-actual-loops metadata))
             (setf started-p t))
           (flet ((measure ()
                    (if usage (with-plan-resource-target (metadata usage) (pull)) (pull))))
             (declare (inline measure))
             (if started
                 (unwind-protect (measure)
                   (record-plan-pull-time metadata started first-p))
                 (measure)))))
       (lambda () (close-sql-iterator input))))))

(defun make-plan-node-cardinality-observer (node)
  "Instrument a fused operator that consumes or produces rows without yielding them."
  (let ((metadata (and *query-plan-instrumentation-p* *cte-active-plan*
                       (gethash node (query-plan-metadata *cte-active-plan*)))))
    (when metadata
      (lambda (operation)
        (let* ((result nil)
               (rows 0)
               (iterator
                 (instrument-physical-plan-iterator
                  node (make-sql-iterator
                        (lambda ()
                          (multiple-value-setq (result rows) (funcall operation))
                          (values nil nil))))))
          (unwind-protect (sql-iterator-next iterator)
            (close-sql-iterator iterator))
          (incf (plan-node-metadata-actual-row-count metadata) rows)
          (values result rows))))))
