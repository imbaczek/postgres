;;;; Order scalar and projected inputs, merge keys and deferred set projections.

(in-package #:pg)

(defun make-distinct-on-hash-input (input order node)
  "Hash materialized grouping keys and restore the first input row and its metadata."
  (let* ((width (length order))
         (keys (loop for index in (second node)
                     for expression = (car (nth index order))
                     collect (annotate-expression-collation
                              (list :col (1+ index) :type (expr-type expression))
                              (expr-collation expression) nil)))
         (source (lambda (emit)
                   (map-sql-iterator
                    input
                    (lambda (row)
                      (let ((record (make-array (+ width 3))))
                        (loop for entry in order for index from 0
                              do (setf (aref record index) (select-order-value (car entry) row)))
                        (setf (aref record width) row
                              (aref record (+ width 1)) (datum-origins-for-spill *query-row-origins*)
                              (aref record (+ width 2)) *query-row-presence*)
                        (let ((*query-row-origins* nil))
                          (funcall emit record)))))))
         (winners (instrument-physical-plan-iterator
                   node (make-hash-aggregate-batch-iterator
                         source keys nil (max 1 (effective-query-work-memory-bytes)) 0 :input input))))
    (make-sql-iterator
     (lambda ()
       (multiple-value-bind (record present) (sql-iterator-next winners)
         (when present
           (values (cons (subseq record 0 (fourth node)) (aref record width))
                   t (datum-origins-from-spill (aref record (+ width 1)))
                   nil (aref record (+ width 2))))))
     (lambda () (close-sql-iterator winners)))))

(defun hash-distinct-on-sort-order (input-order distinct-node)
  "Sort the already evaluated DISTINCT ON keys by output position."
  (loop for (expression . options) in input-order
        for position from 1 to (fourth distinct-node)
        collect (cons (annotate-expression-collation
                       (list :sort-output position :type (expr-type expression))
                       (expr-collation expression) nil)
                      options)))

(defun make-plan-sort-buffer (node input order metadata sorted-item-consumer distinct-node
                              &key limit scratch source projected-only-p)
  "Bind the plan's DISTINCT ON strategy before entering the shared sorter.
Building hash winners can itself require a plain overflow sort. Open that
input lazily under the sorter's temporary owner, even for an unordered result."
  (let ((hash-p (eq (first distinct-node) :hash-distinct-on)))
    (make-select-sort-iterator
     input (if hash-p (hash-distinct-on-sort-order order distinct-node) order)
     :metadata metadata :sorted-item-consumer sorted-item-consumer
     :distinct-node distinct-node :sort-node node
     :hash-input-factory (when hash-p (lambda () (make-distinct-on-hash-input input order distinct-node)))
     :limit limit :scratch scratch :source source :projected-only-p projected-only-p)))

(defun sorted-project-set-keys (order deferred target-count)
  "Return normalized sort keys and their extra source expressions in SQL order."
  (let ((extra nil) (slot target-count))
    (values
     (loop for entry in order
           for expression = (car entry)
           collect (if (eq (first expression) :sort-output)
                       (progn
                         (setf (aref deferred (1- (second expression))) nil)
                         entry)
                       (progn
                         (push expression extra)
                         (cons (annotate-expression-collation
                                (list :sort-output (incf slot)
                                      :type (expr-type expression) :typmod (or (expr-typmod expression) -1))
                                (expr-collation expression) nil)
                               (cdr entry)))))
     (nreverse extra))))

(defun make-sorted-project-set-iterator (node project set-node width calls relations metadata &optional sorted-item-consumer distinct-node)
  "Sort source rows before expansion when no sort key depends on a set result.

Cache ordinary targets and their origins per source row.  Source origins travel
through the sort after the target origins, then accompany each expanded input.
Bare set targets use target-list attempt order; wrapped set results remain a
separate projection. Closing the result closes the sort and its source."
  (let* ((targets (second project))
         (target-count (length targets))
         (capture-p *datum-origin-capture*)
         (deferred
           (map 'vector
                (lambda (target)
                  (or (project-set-expression-dependent-p
                       (getf target :expr) width (length calls) targets)
                      (defer-volatile-sort-target-p target)))
                targets))
         (bare-p (project-set-projection-targets-p targets width (length calls))))
    (multiple-value-bind (order extra) (sorted-project-set-keys (second node) deferred target-count)
      (let* ((cache nil)
             (cache-origins nil)
             (attempt-values nil)
             (attempt-origins nil)
             (transform
               (lambda (environment)
                 (multiple-value-bind (row origins)
                     (make-sort-project-input-row environment targets deferred)
                   (let ((keys (map 'vector
                                    (lambda (expression) (eval-expr expression environment))
                                    extra)))
                     ;; Sort before expansion evaluates these keys once per input.
                     (dolist (expression (or (fourth project) (fifth set-node)))
                       (eval-expr expression environment))
                     (setf (car row) (concatenate 'vector (car row) keys))
                     (values row t origins)))))
             (source (make-mapping-sql-iterator
                      (make-physical-plan-iterator (third set-node) relations) transform))
             (sorted (make-plan-sort-buffer node source order metadata sorted-item-consumer distinct-node))
             (input
               (make-mapping-sql-iterator
                sorted
                (lambda (row)
                  (unless (= (length (cdr row)) width)
                    (error "ProjectSet input width differs from its plan"))
                  (setf cache (subseq (car row) 0 target-count)
                        cache-origins (and capture-p
                                           (subseq *query-row-origins* 0 target-count)))
                  (values (cdr row) t
                          (and capture-p (subseq *query-row-origins* target-count))))))
             (expanded
               (instrument-physical-plan-iterator
                set-node
                (make-project-set-iterator
                 input calls
                 :attempt-function
                 (when bare-p
                   (lambda (environment set-values step-set)
                     (setf attempt-values (copy-seq cache)
                           attempt-origins (and capture-p (copy-seq cache-origins)))
                     (loop for target in targets for index from 0
                           for expression = (getf target :expr)
                           do (cond
                                ((and (eq (first expression) :col)
                                      (< width (second expression))
                                      (<= (second expression) (+ width (length calls))))
                                 (let ((slot (- (second expression) width 1)))
                                   (funcall step-set slot)
                                   (setf (aref attempt-values index) (aref set-values slot))))
                                ((aref deferred index)
                                 (multiple-value-bind (value origin)
                                     (if capture-p
                                         (eval-expr-with-origin expression environment *query-row-origins*)
                                         (values (eval-expr expression environment) nil))
                                   (setf (aref attempt-values index) value)
                                   (when attempt-origins
                                     (setf (aref attempt-origins index) origin)))))))))))
             (output
               (instrument-physical-plan-iterator
                project
                (make-mapping-sql-iterator
                 expanded
                 (lambda (environment)
                   (if bare-p
                       (values (cons attempt-values environment) t attempt-origins)
                       (let ((*query-row-origins*
                               (and capture-p
                                    (concatenate 'vector cache-origins *query-row-origins*))))
                         (multiple-value-bind (row origins)
                             (finish-sort-project-row (cons cache environment) targets deferred)
                           (values row t origins)))))))))
        (if (eq (first node) :top-n)
            (make-limit-sql-iterator (third node) output)
            output)))))

(defun make-scalar-sort-source (project relations scratch)
  "Fuse a terminal integer projection with its filter. Both paths use
the same checked reader. Index scans keep ordinary TID and visibility handling."
  (let* ((input (third project))
         (filtered (eq (first input) :filter))
         (scan (if filtered (third input) input)))
    (when (and (= 1 (length (second project))) (member (first scan) '(:seq-scan :index-scan))
               (not *statement-statistics-store*) (not *select-toast-slice-plan*))
      (let* ((relation (physical-scan-relation scan relations))
             (table (getf relation :table))
             (columns (pg-class-columns table))
             (slot (1- (second (getf (first (second project)) :expr))))
             (snapshot *current-snapshot*)
             (residual (and filtered (index-scan-residual-filter (second input) scan relations))))
        (when (and (not (getf relation :row-source)) (notany #'pg-column-dropped-p columns)
                   (scan-integer-column-p columns slot))
          (multiple-value-bind (reader fallback)
              (if residual
                  (make-integer-scalar-reader table slot residual)
                  (make-scalar-page-reader table slot snapshot))
            (when reader
              (if (eq (first scan) :index-scan)
                  (values nil
                          (make-physical-index-iterator
                           scan relations relation
                           :project-visible
                           (lambda (page start limit infomask)
                             (let ((value (read-visible-scalar-value reader fallback page start limit infomask)))
                               (when value
                                 (setf (svref (car scratch) 0) value)
                                 (car scratch))))))
                  (lambda (consume)
                    (flet ((scan-page (page my-xid cache)
                             (do-visible-scalar-values (value page snapshot my-xid cache reader fallback)
                               ;; The collector exchanges SCRATCH on admission.
                               (setf (svref (car scratch) 0) value)
                               (funcall consume (car scratch)))
                             0))
                      (declare (dynamic-extent #'scan-page))
                      (map-heap-scan-pages table #'scan-page)))))))))))

(defun projected-top-n-scratch (project relations order)
  "Provide exchangeable slots for a terminal scan projection.
Identity scans can lend the source vector itself. A subset or reordered
projection needs its own vector, and every sort key must use that vector."
  (when (and (eq (first project) :project) (not (fourth project))
             (projected-sort-keys-p order)
             (every (lambda (target) (eq (first (getf target :expr)) :col)) (second project)))
    (let* ((scan (plan-input-below-filters (third project)))
           (relation (and (member (first scan) '(:seq-scan :index-scan))
                          (physical-scan-relation scan relations))))
      (when (and relation (not (getf relation :join-order-base)) (not (getf relation :virtual-p)))
        (let* ((targets (second project))
               (columns (pg-class-columns (getf relation :table)))
               (bound (and order (null (cdr order))
                           (top-n-item-size-bound
                            (map 'vector (lambda (target)
                                           (aref columns (1- (second (getf target :expr)))))
                                 targets)
                            (1- (second (caar order)))))))
          (cons (make-array (length targets))
                (when bound (make-top-n-key-cutoff :item-size-bound bound))))))))

(defun make-top-n-input-iterator (project relations order projected-only-p)
  "Return an input iterator, mutable collector state and an optional source.
When the third value is present it replaces the iterator, which is NIL.
The state's CAR holds a reusable row and its CDR holds an optional key cutoff.
The sorter takes ownership of retained vectors before the scanner can overwrite them."
  (let* ((reuse-p (not (or *datum-origin-capture* *query-plan-instrumentation-p* *query-sort-project*)))
         (input (and reuse-p (identity-projection-input project relations)))
         (scratch (and reuse-p projected-only-p (not input)
                       (projected-top-n-scratch project relations order))))
    (when scratch
      (multiple-value-bind (source iterator) (make-scalar-sort-source project relations scratch)
        (when (or source iterator)
          (return-from make-top-n-input-iterator (values iterator scratch source))))
      (let ((project-row (bind-slot-projection (second project) :scratch scratch)))
        (return-from make-top-n-input-iterator
          (values (make-mapping-sql-iterator
                   (make-borrowing-scan-input (third project) relations)
                   (lambda (row) (values (funcall project-row row nil) t nil)))
                  scratch))))
    (if input
        (let* ((key (and (null (cdr order)) (caar order)))
               (cutoff (when (and (member (first key) '(:col :sort-output))
                                  (member (expr-type key) '(:text :varchar :uuid :int2 :int4 :int8)))
                         (make-top-n-key-cutoff :slot (1- (second key))
                                                :descending-p (order-descending-p (cdar order)))))
               (scratch (cons (make-array (length (second project))) cutoff)))
          (values (make-reusable-identity-scan-iterator input relations scratch) scratch))
        (make-physical-plan-iterator project relations))))

(defun sort-merge-keys (keys uuid-p)
  "Verify monotonicity on the full input before skipping the general sort.
Equal keys are interchangeable. Reverse a descending run in place and
keep the specialized integer sort for inputs with mixed directions."
  (let ((direction 0))
    (loop for i from 1 below (length keys)
          for order = (merge-key-compare (aref keys i) (aref keys (1- i)))
          unless (zerop order)
            do (cond ((zerop direction) (setf direction order))
                     ((/= direction order)
                      (return-from sort-merge-keys
                        (if uuid-p
                            (sort keys (lambda (a b) (minusp (sql-uuid-compare a b))))
                            (sort keys #'<))))))
    (if (minusp direction) (nreverse keys) keys)))

(defun make-merge-key-sort (child relations relation order rows)
  "Sort one-column scans as signed values or owned UUIDs and a NULL count.
General sort items carry row metadata and an ordinal. Here presence is
constant and all ties are interchangeable. Fall back to the general
sort on overflow without rescanning. Check actual order before skipping
the sort because sampled correlation cannot prove monotonicity."
  (let* ((input (make-sequential-select-scan-iterator child relations relation :reuse-row-p t))
         (memory (effective-query-work-memory-bytes))
         (uuid-p (eq :uuid (pg-column-type (aref (pg-class-columns (getf relation :table)) 0))))
         ;; A UUID retains a vector slot, its wrapper and sixteen octets.
         (key-bytes (if uuid-p 56 8))
         ;; Leave space for the external sorter even at full capacity.
         (capacity (min +radix-sort-chunk-positions+ (floor memory (max 32 (+ key-bytes 8)))
                        (ash 1 (integer-length rows))))
         (keys (make-array capacity :element-type (if uuid-p t '(signed-byte 64)) :fill-pointer 0))
         (nulls 0) (position 0) (presence nil) (started nil) (external nil))
    (labels ((take-key ()
               (cond ((< position (length keys))
                      (values (vector (aref keys (prog1 position (incf position)))) t nil nil presence))
                     ((plusp nulls)
                      (decf nulls)
                      (values (vector +null+) t nil nil presence))))
             (overflow-input ()
               (multiple-value-bind (row found) (take-key)
                 (unless found
                   (multiple-value-setq (row found) (sql-iterator-next input))
                   (when found (setf row (copy-seq row))))
                 (when found (values (cons row row) t nil nil presence))))
             (prepare ()
               (loop while (< (length keys) capacity)
                     do (multiple-value-bind (row found origins toast sources) (sql-iterator-next input)
                          (declare (ignore origins toast))
                          (unless found
                            (setf keys (sort-merge-keys keys uuid-p))
                            (return-from prepare))
                          (setf presence sources)
                          (let ((key (svref row 0)))
                            (if (eq key +null+) (incf nulls) (vector-push key keys)))))
               (setf external (make-select-sort-iterator
                               (make-sql-iterator #'overflow-input) order
                               :memory-limit (- memory (* key-bytes capacity)) :window-p t))))
      (make-sql-iterator
       (lambda ()
         (unless started (prepare) (setf started t))
         (if external
             (multiple-value-bind (pair found origins toast sources) (sql-iterator-next external)
               (declare (ignore origins toast))
               (when found (values (cdr pair) t nil nil sources)))
             (take-key)))
       (lambda ()
         (unwind-protect (close-sql-iterator external) (close-sql-iterator input)))))))

(defun make-slot-sort-input (project relations order)
  "Lend the scan row to a terminal sort until it has extracted its keys.
A normal Project retains the environment alongside every output. Here only
the projected vector and evaluated keys survive the next scan pull."
  (when (and (eq (first project) :project) (not (fourth project))
             (eq (first (third project)) :seq-scan)
             (every (lambda (target) (eq (first (getf target :expr)) :col)) (second project))
             (every (lambda (entry) (member (caar entry) '(:col :sort-output))) order))
    (let* ((scan (third project))
           (relation (physical-scan-relation scan relations))
           (project-row (bind-slot-projection (second project)))
           (pair (cons nil nil)))
      (instrument-physical-plan-iterator
       project
       (make-mapping-sql-iterator
        (instrument-physical-plan-iterator
         scan (make-sequential-select-scan-iterator scan relations relation :reuse-row-p t))
        (lambda (row)
          (setf (car pair) (funcall project-row row nil)
                (cdr pair) row)
          (values pair t nil)))))))

(defun make-physical-sort-iterator (node relations sorted-item-consumer distinct-node)
  "Select the input and projection strategy before building the blocking sort."
  (let ((child (physical-buffered-node-child node))
        (metadata (when (and *query-plan-instrumentation-p* *cte-active-plan*)
                    (gethash node (query-plan-metadata *cte-active-plan*)))))
    (when (eq (fourth node) :merge-input)
      (let ((relation (physical-scan-relation child relations)))
        (when (and (not *query-plan-instrumentation-p*) (not *datum-origin-capture*)
                   (>= (effective-query-work-memory-bytes) 32)
                   (= (length (pg-class-columns (getf relation :table))) 1))
          (return-from make-physical-sort-iterator
            (make-merge-key-sort child relations relation (second node) (fifth node)))))
      ;; Keep the original row, presence and origins through spill.
      (let* ((input (make-physical-plan-iterator child relations))
             (pairs (make-mapping-sql-iterator input (lambda (row)
                                                       (values (cons row row) t *query-row-origins*))))
             (sort (make-select-sort-iterator pairs (second node) :metadata metadata :window-p t :sort-node node)))
        (return-from make-physical-sort-iterator
          (make-mapping-sql-iterator sort (lambda (item) (values (cdr item) t *query-row-origins*))))))
    ;; If a key needs an SRF value, keep expansion below sort instead of
    ;; moving it above the sort and changing the key's evaluation point.
    (multiple-value-bind (set-node width calls)
        (postponable-sort-project-set node child distinct-node)
      (when set-node
        (return-from make-physical-sort-iterator
          (make-sorted-project-set-iterator node child set-node width calls relations metadata
                                            sorted-item-consumer distinct-node))))
    (let* ((deferred (unless (and distinct-node (eql (fourth distinct-node) 0))
                       (sort-projection-deferred-slots node child)))
           (*query-sort-project* (and deferred (cons child deferred)))
           (bounded-p (eq (first node) :top-n))
           (projected-only-p (and (not (eq (first distinct-node) :hash-distinct-on))
                                  (eq (or distinct-node node) *select-terminal-sort-node*)
                                  (null deferred)
                                  (not *datum-origin-capture*))))
      (multiple-value-bind (input scratch source remapped-order)
          (if bounded-p
              (make-top-n-input-iterator child relations (second node) projected-only-p)
              (multiple-value-bind (borrowed order)
                  (when (and projected-only-p (not distinct-node) (not sorted-item-consumer))
                    (or (make-slot-sort-input child relations (second node))
                        (make-sorted-window-input child relations (second node))))
                (if borrowed (values borrowed nil nil order)
                    (make-physical-plan-iterator child relations))))
        (let ((buffer (make-plan-sort-buffer
                       node input (or remapped-order (second node)) metadata sorted-item-consumer distinct-node
                       :scratch scratch :source source :limit (and bounded-p (third node))
                       :projected-only-p projected-only-p)))
          (if deferred
              (make-mapping-sql-iterator
               buffer
               (lambda (row)
                 (multiple-value-bind (projected origins)
                     (finish-sort-project-row row (second child) deferred)
                   (values projected t origins))))
              buffer))))))

(defun make-window-projection-input (child relations)
  "Borrow only the scan vector. WINDOW-INPUT-WITH-ORIGINS copies its
slots into a private padded row before the next pull. Restrict borrowing
to plain columns so no expression can retain the scan environment."
  (let ((input (third child)))
    (if (and (eq (first input) :seq-scan)
             (not (or *query-plan-instrumentation-p* *datum-origin-capture*))
             (every (lambda (expr) (eq (first expr) :col)) (second child)))
        (make-sequential-select-scan-iterator input relations (physical-scan-relation input relations)
                                              :reuse-row-p t)
        (make-physical-plan-iterator input relations))))
