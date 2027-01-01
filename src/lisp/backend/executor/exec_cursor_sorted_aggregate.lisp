;;;; Prepare ordered input, share aggregate sorts and advance groups.

(in-package #:pg)

(defun direct-aggregate-scan-table (relation)
  "Return the table when each slot is already in heap order. Other sources
need the usual materialization, leaf remapping or join row placement."
  (let ((table (getf relation :table)))
    (when (and table (not (getf relation :partition-slots))
               (not (getf relation :row-source)) (not (getf relation :virtual-p))
               (not (getf relation :join-order-base))
               (notany #'pg-column-dropped-p (pg-class-columns table)))
      table)))

(defun grouped-scan-prefix-layout (columns groups descriptors)
  "Find a fixed prefix covering direct group keys and plain aggregate inputs.
The aggregate copies these values into its own row before advancing the scan."
  (multiple-value-bind (slots width) (plain-aggregate-slots groups descriptors)
    (when (and slots (< width (length columns)))
      (make-fixed-heap-row-layout (subseq columns 0 width)))))

(defun make-sorted-aggregate-input (child relations groups descriptors)
  "Borrow rows for immediate aggregation. Keep per-row instrumentation when
only one input column is needed by a SUM or shared integer transitions."
  (when (and (null groups)
             (member (first (if (eq (first child) :filter) (third child) child))
                     '(:index-scan :index-only-scan))
             (plain-aggregate-slots groups descriptors))
    ;; Only the vector is borrowed. MIN and MAX can retain a datum.
    (return-from make-sorted-aggregate-input (make-borrowing-scan-input child relations)))
  (when (and (null groups)
             (or (member (first child) '(:nested-loop-join :hash-join :merge-join))
                 (and (eq (first child) :filter)
                      (member (first (third child)) '(:nested-loop-join :hash-join :merge-join))
                      (simple-scalar-expression-p (second child) t t)))
             (every (lambda (descriptor)
                      (let ((input (getf descriptor :input)))
                        (and (plain-scalar-aggregate-p descriptor)
                             (or (null input) (simple-scalar-expression-p input t t)
                                 (and (eq (first input) :func)
                                      (eq (first (nth-value 1 (native-length-input input))) :col))))))
                    descriptors))
    (flet ((join-input (node relations)
             (when (eq (first node) :merge-join)
               (return-from join-input
                 (instrument-physical-plan-iterator node (make-physical-merge-iterator node relations t))))
             (when (eq (first node) :hash-join)
               (return-from join-input
                 (instrument-physical-plan-iterator node (make-physical-hash-join-iterator node relations :reuse-row-p t))))
             ;; MIN and MAX can retain a text value across pulls. Restrict
             ;; string reuse to direct inputs with no intervening filter.
             (let ((borrow-text-p
                     (and (eq child node)
                          (every (lambda (descriptor)
                                   (let ((input (getf descriptor :input)))
                                     (and (member (getf descriptor :kind) '(:count :count-expr :sum :avg))
                                          (or (null input) (eq (first input) :col)))))
                                 descriptors))))
               (instrument-physical-plan-iterator
                node (make-physical-join-iterator node relations nil t borrow-text-p)))))
      (return-from make-sorted-aggregate-input
        (if (eq (first child) :filter)
            (instrument-physical-plan-iterator
             child (make-physical-filter-iterator child relations nil nil #'join-input))
            (join-input child relations)))))
  (when (and groups (eq (first child) :seq-scan) (not *datum-origin-capture*)
             (not *select-toast-slice-plan*) (every #'plain-scalar-aggregate-p descriptors))
    (let* ((relation (physical-scan-relation child relations))
           (table (direct-aggregate-scan-table relation)))
      (when table
        ;; The sort retains its own projection. Computed keys may read
        ;; any column, but the scan can still reuse the input vector.
        (let ((layout (grouped-scan-prefix-layout (pg-class-columns table) groups descriptors)))
          (return-from make-sorted-aggregate-input
            (instrument-physical-plan-iterator
             child (make-sequential-select-scan-iterator child relations relation
                                                         :reuse-row-p t :prefix-layout layout)))))))
  (let* ((expression (and (null groups) (not *datum-origin-capture*) (eq (first child) :seq-scan)
                          (or (getf (ungrouped-sum-descriptor groups descriptors) :input)
                              (shared-aggregate-column descriptors))))
         (column (case (first expression)
                   (:col expression)
                   (:func (nth-value 1 (native-length-input expression))))))
    (when (eq (first column) :col)
      (let* ((relation (physical-scan-relation child relations))
             (table (getf relation :table)))
        (when table
          (let ((scratch (list (make-array (length (pg-class-columns table)))))
                (slot (1- (second column))))
            (return-from make-sorted-aggregate-input
              (instrument-physical-plan-iterator
               child (make-select-scan-iterator child relations nil nil nil nil nil scratch nil nil slot)))))))
    (make-physical-plan-iterator child relations)))

(defun shared-string-aggregate-sort-order (descriptors)
  "Recognize ordinary STRING_AGGs that can consume the same stable row order."
  (when (and (rest descriptors) (not *query-sort-arena-limit-bytes*)
             (every (lambda (descriptor)
                      (let ((input (getf descriptor :input)))
                        (and (eq (getf descriptor :kind) :string-agg)
                             (not (getf descriptor :aggregate-filter))
                             (eq (first input) :array)
                             (every (lambda (argument) (member (first argument) '(:col :const)))
                                    (second input)))))
                    descriptors))
    (let ((order (aggregate-index-order (first descriptors))))
      (when (and order (every (lambda (descriptor) (equal (aggregate-index-order descriptor) order))
                              (rest descriptors)))
        order))))

(defun aggregate-descriptor-without-sort (descriptor)
  (let ((copy (copy-list descriptor)))
    (remf copy :aggregate-sort)
    copy))

(defun make-shared-string-aggregate-input (input order descriptors)
  "Sort one projection of the referenced columns and return remapped transitions.
Only direct column reads and constants may move from scan order to replay."
  (let ((slots (make-hash-table :test #'eql))
        (columns nil))
    (flet ((projected-slot (column)
             (let ((source (second column)))
               (or (gethash source slots)
                   (setf (gethash source slots) (length (push column columns)))))))
      (let* ((sort-order
               (loop for (key . direction) in order
                     collect (cons (list :sort-output (projected-slot key) :type (expr-type key))
                                   direction)))
             (remapped
               (loop for descriptor in descriptors
                     for copy = (aggregate-descriptor-without-sort descriptor)
                     for arguments = (getf copy :input)
                     do (setf (getf copy :input)
                              (list* :array
                                     (loop for expression in (second arguments)
                                           collect (if (eq (first expression) :col)
                                                       (list* :col (projected-slot expression) (cddr expression))
                                                       expression))
                                     (cddr arguments)))
                     collect copy))
             (projection (coerce (nreverse columns) 'vector))
             (rows (make-mapping-sql-iterator
                    input
                    (lambda (row)
                      (values (map 'vector (lambda (column) (eval-expr column row)) projection) t)))))
        (values (make-select-sort-iterator rows sort-order :raw-projection-p t) remapped)))))

(defun direct-string-aggregate-bindings (descriptors)
  "Bind column slots and constant delimiters for already ordered STRING_AGG.
The general aggregate input evaluator handles expressions, FILTER, and sorting."
  (loop for descriptor in descriptors
        for input = (getf descriptor :input)
        for arguments = (second input)
        unless (and (eq (getf descriptor :kind) :string-agg)
                    (not (getf descriptor :aggregate-sort))
                    (not (getf descriptor :aggregate-filter))
                    (eq (first input) :array)
                    (not (getf (cddr input) :multidims))
                    (= (length arguments) 2)
                    (eq (caar arguments) :col)
                    (eq (first (second arguments)) :const))
          do (return-from direct-string-aggregate-bindings nil)
        collect (cons (1- (second (first arguments))) (second (second arguments)))))

(defun make-direct-string-aggregate-iterator (input descriptors bindings)
  "Consume already ordered rows with the existing STRING_AGG transition.
The private argument pairs are reused because stepping copies their contents."
  (let ((done nil)
        (pairs (map 'vector (lambda (binding) (vector +null+ (cdr binding))) bindings))
        (slots (map 'vector #'car bindings)))
    (make-sql-iterator
     (lambda ()
       (unless done
         (setf done t)
         (with-aggregate-transition-states (states descriptors)
           (loop
             (multiple-value-bind (row present) (sql-iterator-next input)
               (unless present (return))
               (dotimes (index (length pairs))
                 (let ((pair (svref pairs index)))
                   (setf (svref pair 0) (aref row (svref slots index)))
                   (append-string-aggregate-value (svref states index) pair)))))
           (values (aggregate-transition-results states descriptors t #()) t nil))))
     (lambda () (close-sql-iterator input)))))

(defun aggregate-group-prefix-equal-p (group row)
  "Compare already evaluated group slots in the order of ExecBuildGroupingEqual.
GROUPING-ROWS-EQUAL-P evaluates expressions against source rows instead."
  (loop for i downfrom (1- (length group)) to 0
        always (sql-grouping-value-equal-p (aref group i) (aref row i))))

(defun bind-grouped-aggregate-inputs (keys descriptors)
  "Prepare one projection in group-key and transition order for the sort.
Only immutable scalar values can outlive a borrowed input row without a
copy. Decline the entire projection if any input needs row metadata,
a filter or a separate aggregate sort."
  (when (and keys (not *datum-origin-capture*) (not *statement-statistics-store*)
             (every #'plain-scalar-aggregate-p descriptors))
    (let* ((inputs (append keys (mapcar (lambda (item) (getf item :input)) descriptors)))
           (readers (map 'simple-vector
                         (lambda (input)
                           (if input
                               (or (bind-integer-aggregate-expression input)
                                   (return-from bind-grouped-aggregate-inputs nil))
                               (constantly +null+)))
                         inputs))
           (width (length readers)))
      (lambda (row)
        (let ((values (make-array width)))
          (dotimes (i width values)
            (setf (svref values i) (funcall (svref readers i) row))))))))

(defun make-sorted-aggregate-iterator (input group-keys descriptors &optional scan-polls-p)
  "Finalize one group per pull, preserving the first row of the next group.
The current group's transition states are closed before the row is returned,
including when finalization or input evaluation fails."
  (let ((sum (ungrouped-sum-descriptor group-keys descriptors)))
    (when sum
      (return-from make-sorted-aggregate-iterator
        (make-ungrouped-sum-iterator input (getf sum :input) (getf sum :type) scan-polls-p))))
  (when (and (null group-keys) (every #'plain-scalar-aggregate-p descriptors))
    (return-from make-sorted-aggregate-iterator
      (make-ungrouped-scalar-iterator input descriptors scan-polls-p)))
  (when (and (null group-keys) (not *datum-origin-capture*))
    (let ((order (shared-string-aggregate-sort-order descriptors)))
      (when order
        (multiple-value-bind (sorted remapped)
            (make-shared-string-aggregate-input input order descriptors)
          (return-from make-sorted-aggregate-iterator
            (make-sorted-aggregate-iterator sorted nil remapped))))))
  (when (and (null group-keys) (not *datum-origin-capture*))
    (let ((bindings (direct-string-aggregate-bindings descriptors)))
      (when bindings
        (return-from make-sorted-aggregate-iterator
          (make-direct-string-aggregate-iterator input descriptors bindings)))))
  (let* ((width (length group-keys))
         ;; Evaluated rows already begin with their grouping keys. Keep the
         ;; metadata-bearing sort only when datum origins must survive spill.
         (projected-p (and group-keys (not *datum-origin-capture*)))
         (slots (and group-keys (plain-aggregate-slots group-keys descriptors)))
         (project (unless slots (bind-grouped-aggregate-inputs group-keys descriptors)))
         (kinds (when (or slots project)
                  (map 'simple-vector (lambda (item) (getf item :kind)) descriptors)))
         (keys (loop for key in group-keys for position from 1
                     collect (annotate-expression-collation
                              (list (if projected-p :sort-output :col) position :type (expr-type key) :typmod (expr-typmod key))
                              (expr-collation key) nil)))
         (missing-collation-p
           (some (lambda (descriptor)
                   (loop for (nil type nil collation) in (getf (getf descriptor :aggregate-sort) :keys)
                           thereis (missing-scalar-sort-collation-p type collation)))
                 descriptors))
         (tracks-transition-origins-p (some #'aggregate-transition-retains-origin-p descriptors))
         ;; Ungrouped transitions consume the row before pulling another.
         (scratch-row (unless keys (cons nil (make-array (length descriptors)
                                                         :initial-element +null+))))
         (order-readers (bind-aggregate-order-readers descriptors))
         (read-string-input (when scratch-row
                              (bind-ungrouped-ordered-string-input descriptors order-readers)))
         (evaluated (make-mapping-sql-iterator
                     input
                     (lambda (row)
                       (when missing-collation-p
                         (report-indeterminate-comparison-collation "<"))
                       (cond
                         (slots
                          (let ((values (make-array (length slots))))
                            (dotimes (i (length slots))
                              (let ((slot (svref slots i)))
                                (setf (svref values i) (if slot (aref row slot) +null+))))
                            (values values t nil)))
                         ((and project (not *toast-slice-current*)) (values (funcall project row) t nil))
                         ((and read-string-input (not *datum-origin-capture*))
                          (setf (svref (cdr scratch-row) 0) (funcall read-string-input row))
                          (values scratch-row t nil))
                         (t
                          (multiple-value-bind (values origins)
                              (aggregate-input-row row group-keys descriptors
                                                   (cdr scratch-row) order-readers)
                            (values (if projected-p values (or scratch-row (cons nil values))) t origins)))))))
         (ordered (if keys
                      (make-select-sort-iterator evaluated (mapcar #'list keys) :raw-projection-p projected-p)
                      evaluated))
         (pending nil)
         (pending-origins nil)
         (pull-pending
           (lambda ()
             (multiple-value-bind (row present origins) (sql-iterator-next ordered)
               (setf pending (and present (if projected-p row (cdr row)))
                     pending-origins origins))))
         (done nil))
    (make-sql-iterator
     (lambda ()
       (unless done
         ;; An ungrouped aggregate has a transition even with no input rows.
         (when (and missing-collation-p (null keys))
           (report-indeterminate-comparison-collation "<"))
         (unless pending (funcall pull-pending))
         (if (and keys (null pending))
             (progn (setf done t) (values nil nil))
             (with-aggregate-transition-states (states descriptors)
               (let ((group (if pending (subseq pending 0 width) #()))
                     (group-origins (and pending-origins (subseq pending-origins 0 width)))
                     (transition-origins (make-array (length descriptors) :initial-element nil)))
                 (loop while pending
                       do (when (and tracks-transition-origins-p *datum-origin-capture*)
                            (step-aggregate-transition-origins
                             states descriptors pending pending-origins transition-origins width))
                          (cond
                            ((and read-string-input (not *datum-origin-capture*))
                             ;; Sort accepted strings even when the argument is NULL.
                             (let ((value (svref pending 0)))
                               (unless (eq value :aggregate-filter-rejected)
                                 (append-ordered-aggregate-row (svref states 0) value))))
                            (kinds (step-scalar-aggregate-states states kinds pending width))
                            (t (step-aggregate-transition-states states descriptors pending width)))
                          (funcall pull-pending)
                       until (and pending keys (not (aggregate-group-prefix-equal-p group pending))))
                 (setf done (null pending))
                 (values (concatenate 'vector group (aggregate-transition-results states descriptors t group))
                         t (and *datum-origin-capture*
                                (concatenate 'vector
                                             (or group-origins (make-array width :initial-element nil))
                                             transition-origins))))))))
     (lambda () (close-sql-iterator ordered)))))

(defun aggregate-descriptors-for-admitted-input (descriptors groups child relations)
  "Use the direct transition only when the admitted scan proves aggregate order."
  (let* ((filter-conjuncts nil)
         (scan (loop for node = child then (third node)
                     while (eq (first node) :filter)
                     do (setf filter-conjuncts
                              (append (where-conjuncts (second node)) filter-conjuncts))
                     finally (return node)))
         (order (and (null groups) (shared-aggregate-index-order descriptors))))
    (if (and order (eq (first scan) :index-scan))
        (let* ((relation (physical-scan-relation scan relations))
               (table (getf relation :table))
               (path (getf relation :path))
               (range (and path (select-scan-path-range path))))
          (if (and range (select-index-range-ordered-p range)
                   (eq (eighth scan) (if (select-index-range-backward-p range) :backward :forward)))
              (let ((proof (copy-path-for-index-order path)))
                (if (and (satisfy-index-order
                          table proof order nil
                          (index-range-comparisons
                           (append (where-conjuncts (select-scan-path-qual path)) filter-conjuncts) 0))
                         (eql (select-index-range-backward-p (select-scan-path-range proof))
                              (select-index-range-backward-p range)))
                    (mapcar (lambda (descriptor)
                              (let ((copy (copy-list descriptor)))
                                (remf copy :aggregate-sort)
                                copy))
                            descriptors)
                    descriptors))
              descriptors))
        descriptors)))
