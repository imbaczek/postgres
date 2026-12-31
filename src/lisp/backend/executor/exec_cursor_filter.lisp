;;;; Filter rows from sequential, index and partition scans with shared predicate bindings.

(in-package #:pg)

(defun make-prefiltered-scan (node relations qual slot comparison &optional bindings reuse-row-p bound-test)
  "Reject mismatches before projection or TOAST materialization.
The ordinary filter checks survivors and tuples with a noncanonical layout."
  (when (and (or (eq (first node) :seq-scan)
                 (and bindings (eq (first node) :index-scan)))
             (not *query-plan-instrumentation-p*)
             (not *datum-origin-capture*) (not *select-toast-slice-plan*))
    (multiple-value-bind (index accept row-test)
        (cond (bindings nil)
              ((text-span-comparison-p comparison) (values slot nil))
              ;; Reuse the row filter's binding so page rejection cannot
              ;; evaluate a checked bound earlier or repeat its evaluation.
              ((and bound-test slot (eq (first qual) :binop)
                    (member (expr-type (third qual)) '(:int2 :int4 :int8))
                    (member (expr-type (fourth qual)) '(:int2 :int4 :int8)))
               (values slot bound-test))
              (t (bind-leading-integer-comparison qual)))
      (when (or bindings index)
        (let* ((relation (physical-scan-relation node relations))
               (columns (pg-class-columns (getf relation :table)))
               (rejector
                 (when (and (not (getf relation :row-source))
                            (not (getf relation :join-order-base))
                            (notany #'pg-column-dropped-p columns))
                   (cond (bindings (make-integer-conjunction-rejector columns bindings))
                         (accept (make-integer-column-page-predicate columns index accept t))
                         (t (let ((predicate (make-column-page-predicate columns index nil comparison)))
                              (when predicate
                                (lambda (page start limit infomask)
                                  (multiple-value-bind (match handled) (funcall predicate page start limit infomask)
                                    (values nil (and handled (not match))))))))))))
          (when rejector
            (if (eq (first node) :index-scan)
                (make-physical-index-iterator node relations relation :rejector rejector
                                                                      :scratch (when reuse-row-p (list (make-array (length columns)))))
                (values (make-sequential-select-scan-iterator node relations relation :rejector rejector
                                                                                      :reuse-row-p reuse-row-p)
                        row-test))))))))

(defun bind-implied-hash-equality (qual)
  "A NULL first key stops HASH-JOIN-ROW-HASH before the second operand.
The ordinary comparison evaluates both sides, including checked arithmetic."
  (let ((test (bind-integer-row-comparison qual))
        (first (third qual)))
    (if (eq (first first) :col)
        (let ((slot (1- (second first))))
          (lambda (row) (and (not (eq (aref row slot) +null+)) (funcall test row))))
        test)))

(defun make-physical-filter-iterator (node relations &optional count-only-p probe
                                                       (make-input #'make-physical-plan-iterator) only-slot reuse-row-p)
  (let* ((qual (second node))
         (child (third node))
         (residual (index-scan-residual-filter qual child relations))
         (metadata (and *query-plan-instrumentation-p* *cte-active-plan*
                        (gethash node (query-plan-metadata *cte-active-plan*)))))
    ;; Pass the full predicate to each leaf so it can select the same
    ;; page reader as a direct query. EXPLAIN keeps its original nodes.
    (when (and (eq (first child) :append) (fourth child)
               (not *query-plan-instrumentation-p*) (not probe) (not only-slot)
               (eq make-input #'make-physical-plan-iterator)
               ;; A parent qualification cannot run against leaf slot numbers.
               (notany (lambda (arm) (getf (physical-scan-relation (second arm) relations) :partition-slots))
                       (second child)))
      (return-from make-physical-filter-iterator
        (make-append-sql-iterator
         (second child) relations nil (fourth child)
         (lambda (leaf registered)
           (let ((filter (list :filter qual leaf)))
             (if count-only-p
                 (make-count-input-iterator filter registered)
                 (make-physical-filter-iterator filter registered)))))))
    (when count-only-p
      (let ((scan (make-count-regex-column-scan qual child relations)))
        (when scan (return-from make-physical-filter-iterator scan))))
    (when (or (null residual) (index-range-enforces-integer-filter-p qual child relations))
      (return-from make-physical-filter-iterator
        ;; A surviving filter must see the full row.
        (if only-slot (funcall make-input child relations only-slot)
            (funcall make-input child relations))))
    (multiple-value-bind (fast-filter slot accept-value span-compare bindings)
        (let ((heap-p (and (not *query-plan-instrumentation-p*) (eq (first child) :seq-scan)))
              (operator (and (eq (first qual) :binop) (second qual))))
          (cond ((implied-equality-filter-p node) (bind-implied-hash-equality qual))
                ((eq (first qual) :and)
                 (multiple-value-bind (test checks) (bind-integer-scan-conjunction
                                                     residual (and (not *query-plan-instrumentation-p*)
                                                                   (member (first child) '(:seq-scan :index-scan))))
                   (values test nil nil nil checks)))
                ((and operator (regex-operator-p operator)) (make-regex-column-filter qual heap-p))
                (t (bind-scan-column-filter qual heap-p))))
      (or (and accept-value (not *query-plan-instrumentation-p*)
               (eq (first child) :seq-scan)
               (let ((relation (physical-scan-relation child relations)))
                 (make-sequential-select-scan-iterator
                  child relations relation :filter-slot slot :accept-value accept-value
                  :count-only-p count-only-p :span-compare span-compare
                  :key-slot (and probe (count-join-probe-slot probe))
                  :page-count (when (and probe fast-filter (eq (first qual) :binop)
                                         (member (second qual) '("=" "<>" "<" "<=" ">" ">=") :test #'equal))
                                (make-join-page-counter relation probe fast-filter slot accept-value span-compare)))))
          (multiple-value-bind (scan row-test)
              (make-prefiltered-scan child relations qual slot span-compare bindings reuse-row-p accept-value)
            (when (and scan row-test (not fast-filter)) (setf fast-filter row-test))
            (make-mapping-sql-iterator
             (or scan (funcall make-input child relations))
             (lambda (row)
               (let ((accepted-p (if fast-filter (funcall fast-filter row)
                                     (true-p (eval-expr residual row)))))
                 (when (and metadata (not accepted-p))
                   (incf (plan-node-metadata-filtered-row-count metadata)))
                 (values row accepted-p *query-row-origins*)))
             :preserve-toast-context t))))))

(defun make-borrowing-scan-input (input relations &optional only-slot)
  "Borrow scan vectors through filters for consumers that finish each row
before the next pull. Only a terminal wire receiver can borrow a datum too."
  (case (first input)
    ((:index-scan :index-only-scan)
     (let* ((relation (physical-scan-relation input relations))
            (columns (pg-class-columns (getf relation :table)))
            (scratch (list (make-array (length columns)))))
       (instrument-physical-plan-iterator
        input (make-select-scan-iterator input relations nil nil nil nil nil scratch nil nil only-slot))))
    (:filter
     (instrument-physical-plan-iterator
      input (make-physical-filter-iterator input relations nil nil #'make-borrowing-scan-input only-slot t)))
    (otherwise (make-physical-plan-iterator input relations))))
