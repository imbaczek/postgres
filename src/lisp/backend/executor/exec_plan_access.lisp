;;;; exec_plan_access.lisp -- Plan TOAST demand and catalog access path revalidation.

(in-package #:pg)

(defun aggregate-toast-demand (node relations)
  "Prove source demand for supported single-table aggregate plans.
All group keys, aggregate inputs, filters, and index recheck expressions are
walked; unsupported expressions and plan shapes require full materialization.
For sorted aggregates, the second value describes reads evaluated with the
scan row's TOAST context before grouping. The synthetic projection keeps the
original expression objects because slice lookup uses EQ."
  (when (eq (first node) :limit) (setf node (third node)))
  (case (first node)
    (:sort (setf node (third node)))
    (:top-n (setf node (fourth node))))
  (when (and (eq (first node) :project) (= (length relations) 1))
    (let* ((aggregate (third node))
           (groups (second aggregate))
           (specification (third aggregate)))
      (when (and (member (first aggregate) '(:hash-aggregate :sorted-aggregate))
                 (listp groups)
                 (or (and (eq (first aggregate) :hash-aggregate)
                          (integerp specification) (plusp specification))
                     (and (eq (first aggregate) :sorted-aggregate)
                          (listp specification)
                          (every (lambda (descriptor)
                                   (let ((kind (getf descriptor :kind)))
                                     (and (member kind '(:count :count-expr :sum :avg :min :max :array-agg))
                                          (or (eq kind :count) (getf descriptor :input)))))
                                 specification))))
        (let* ((inputs (if (integerp specification) nil
                           (loop for descriptor in specification
                                 append (remove nil
                                                (list* (getf descriptor :input) (getf descriptor :aggregate-filter)
                                                       (getf (getf descriptor :aggregate-sort)
                                                             :order-inputs))))))
               (targets (mapcar (lambda (expr) (list :expr expr)) (append groups inputs))))
          (let ((projection (list :project targets (fourth aggregate))))
            (values (simple-select-toast-demand projection relations)
                    (when (eq (first aggregate) :sorted-aggregate) projection))))))))

(defun bound-scan-parameter-p (expr)
  "An already bound parameter needs no columns from the scanned heap row.
Outer references and other runtime key expressions still require full fetch."
  (and (consp expr) (eq (first expr) :parameter)
       (integerp (second expr)) (vectorp *query-parameter-values*)
       (<= 1 (second expr) (length *query-parameter-values*))))

(defun walk-toast-demand-expression (expression demand-column mode)
  "Record known column dependencies, returning NIL if the expression needs full fetch."
  (labels ((walk (node)
             (and (consp node)
                  (case (first node)
                    ((:const :bool) t)
                    (:parameter (or (member mode '(:update :wire))
                                    (and (eq mode :select) (bound-scan-parameter-p node))))
                    (:col (funcall demand-column (second node)))
                    (:assignment (and (eq mode :update) (walk (second node))))
                    ((:cast :not :is-null :is-bool :unary :and :or :concat :binop)
                     (every (lambda (position) (walk (nth position node)))
                            (local-expression-operand-shape (first node))))
                    (:func (and (eq mode :select) (listp (third node)) (every #'walk (third node))))
                    (otherwise nil)))))
    (declare (dynamic-extent #'walk))
    (walk expression)))

(defun simple-select-toast-demand (node relations)
  "Find demanded source columns for a simple projection, filters and ordering.
Unrecognized plans and expression forms require full materialization."
  (let ((order nil))
    (when (eq (first node) :limit) (setf node (third node)))
    (when (member (first node) '(:distinct-on :hash-distinct-on)) (setf node (third node)))
    (case (first node)
      (:sort (setf order (second node) node (third node)))
      (:top-n (setf order (second node) node (fourth node))))
    (when (and (eq (first node) :project) (= (length relations) 1))
      (let ((targets (second node)) (scan (third node)) (filters nil))
        (loop while (eq (first scan) :filter)
              do (push (second scan) filters)
                 (setf scan (third scan)))
        (when (and (member (first scan) '(:seq-scan :index-scan))
                   (or (eq (first scan) :seq-scan) (null (physical-index-scan-parameter scan))
                       (bound-scan-parameter-p (physical-index-scan-parameter scan))))
          (let* ((relation (physical-scan-relation scan relations))
                 (table (getf relation :table))
                 (slots nil))
            (labels ((demand-column (slot)
                       (when (and (integerp slot) (<= 1 slot (length (pg-class-columns table))))
                         (pushnew slot slots)
                         t))
                     (walk (expression)
                       (walk-toast-demand-expression expression #'demand-column :select))
                     (walk-order (entry)
                       (and (consp entry)
                            (let ((expr (car entry)))
                              (if (and (consp expr) (eq (first expr) :sort-output))
                                  (let ((slot (second expr)))
                                    (and (integerp slot) (<= 1 slot (length targets))))
                                  (walk expr))))))
              (when (and table (not (getf relation :row-source))
                         (not (getf relation :join-order-base))
                         (every (lambda (target) (walk (getf target :expr))) targets)
                         (every #'walk filters)
                         (every #'walk-order order)
                         (or (eq (first scan) :seq-scan)
                             (let ((path (physical-scan-path scan relation)))
                               (and (or (null (select-scan-path-parameter-expr path))
                                        (bound-scan-parameter-p (select-scan-path-parameter-expr path)))
                                    (or (null (select-scan-path-qual path))
                                        (walk (select-scan-path-qual path)))))))
                (cons table slots)))))))))

(defvar *select-wire-text-demand* nil
  "Physical scan and zero-based slots used only by terminal DataRow writers.")

(defun simple-select-wire-text-demand (node relations &optional result-slots)
  "Prove that selected text columns are used only as terminal result fields.
When RESULT-SLOTS is supplied, unmarked targets consume SQL values."
  (let ((order nil))
    (when (member (first node) '(:distinct-on :hash-distinct-on)) (setf node (third node)))
    (case (first node)
      (:sort (setf order (second node) node (third node)))
      (:top-n (setf order (second node) node (fourth node))))
    (when (and (eq (first node) :project) (= (length relations) 1))
      (let ((targets (second node))
            (scan (third node))
            (filters nil))
        (loop while (eq (first scan) :filter)
              do (push (second scan) filters)
                 (setf scan (third scan)))
        (when (member (first scan) '(:seq-scan :index-scan))
          (let* ((relation (physical-scan-relation scan relations))
                 (table (getf relation :table))
                 (columns (when table (pg-class-columns table)))
                 (candidates nil)
                 (consumed nil))
            (labels ((record-consumer (slot)
                       (when (and (integerp slot) (<= 1 slot (length columns)))
                         (pushnew slot consumed)
                         t))
                     (walk (expression)
                       (walk-toast-demand-expression expression #'record-consumer :wire))
                     (walk-target (target ordinal)
                       (let* ((expr (getf target :expr))
                              (slot (when (eq (first expr) :col) (second expr))))
                         (if (and (or (null result-slots) (= 1 (sbit result-slots ordinal)))
                                  (integerp slot) (<= 1 slot (length columns))
                                  (member (getf target :type) '(:text :varchar))
                                  (member (pg-column-type (aref columns (1- slot))) '(:text :varchar)))
                             (progn (pushnew slot candidates) t)
                             (walk expr))))
                     (walk-order (entry)
                       (let ((expr (first entry)))
                         (if (eq (first expr) :sort-output)
                             (let ((slot (second expr)))
                               (and (integerp slot) (<= 1 slot (length targets))
                                    (walk (getf (nth (1- slot) targets) :expr))))
                             (walk expr)))))
              (when (and table (not (getf relation :row-source))
                         (not (getf relation :join-order-base))
                         (or (null result-slots) (= (length result-slots) (length targets)))
                         (loop for target in targets
                               for ordinal from 0
                               always (walk-target target ordinal))
                         candidates
                         (every #'walk filters)
                         (every #'walk-order order)
                         (or (eq (first scan) :seq-scan)
                             (let ((path (physical-scan-path scan relation)))
                               (and (null (select-scan-path-parameter-expr path))
                                    (or (null (select-scan-path-qual path))
                                        (walk (select-scan-path-qual path)))))))
                (let ((slots (set-difference candidates consumed)))
                  (when slots
                    (cons scan (mapcar #'1- slots))))))))))))

(defun simple-select-toast-slice (node relations)
  "Recognize direct TOAST slice or length projections with no full-value uses.
Return the owning table followed by expression/slot pairs; unrecognized
projection or filter forms fall back to ordinary full materialization."
  (when (eq (first node) :limit) (setf node (third node)))
  (when (and (eq (first node) :project) (= (length relations) 1))
    (let* ((targets (second node)) (child (third node)) (scan child)
                                   (slices nil) (ordinary nil))
      (loop while (eq (first scan) :filter) do (setf scan (third scan)))
      (unless (eq (first scan) :seq-scan)
        (return-from simple-select-toast-slice nil))
      (dolist (target targets)
        (let* ((expression (getf target :expr))
               (args (and (consp expression) (eq (first expression) :func)
                          (null (getf (cdddr expression) :routine-signature))
                          (third expression)))
               (input (first args))
               (column (varchar-text-column-argument input)))
          (if (and args (consp column) (eq (first column) :col)
                   (or
                    (and (member (second expression) '("substr" "substring") :test #'string=)
                         (member (expr-type expression) '(:bytea :text)) (member (length args) '(2 3))
                         (if (eq (expr-type expression) :bytea)
                             (eq (expr-type column) :bytea)
                             (member (expr-type column) '(:text :varchar)))
                         (every (lambda (argument)
                                  (and (consp argument) (eq (first argument) :const)
                                       (eq (expr-type argument) :int4)))
                                (rest args)))
                    (toast-length-mode expression)))
              (push (cons expression (second column)) slices)
              (push target ordinary))))
      (let ((demand (and slices
                         (simple-select-toast-demand (list :project ordinary child) relations))))
        (when (and demand
                   (every (lambda (slice)
                            (let ((slot (cdr slice)))
                              (and (integerp slot)
                                   (<= 1 slot (length (pg-class-columns (car demand)))))))
                          slices))
          (let ((eligible (remove-if (lambda (slice) (member (cdr slice) (cdr demand)))
                                     (nreverse slices))))
            (when eligible (cons (car demand) eligible))))))))

(defun select-plan-toast-access (physical relations)
  "Return the full-value demand and direct slice plan for PHYSICAL."
  (multiple-value-bind (aggregate-demand aggregate-input)
      (aggregate-toast-demand physical relations)
    (let ((slice-plan (simple-select-toast-slice (or aggregate-input physical) relations))
          (demand (or aggregate-demand (simple-select-toast-demand physical relations))))
      (values (if (and slice-plan demand)
                  (cons (car demand)
                        (set-difference (cdr demand) (mapcar #'cdr (cdr slice-plan))))
                  demand)
              slice-plan))))

(defun select-toast-inline-count-slots (mode slice-plan)
  "Return zero-based slots used only by direct counts of the requested kind.
The slice proof already excluded full-value uses. Character counts need an
exact native binding because only that evaluator accepts their private value."
  (let ((counts nil) (decode nil))
    (dolist (slice (cdr slice-plan))
      (let* ((expression (car slice))
             (slot (1- (cdr slice)))
             (argument (ecase mode
                         (:octets (varchar-text-column-argument
                                   (first (third expression)) (getf (cdddr expression) :builtin-argument-types)))
                         (:characters (nth-value 1 (native-length-input expression))))))
        (if (and (eq (toast-length-mode expression) mode) (eq (first argument) :col))
            (pushnew slot counts)
            (pushnew slot decode))))
    (set-difference counts decode)))

(defun physical-plan-node-children (node)
  (let ((children nil))
    (map-query-plan-children (lambda (child) (push child children)) node)
    (nreverse children)))

(defun reconcile-query-plan-access-paths (plan registered-relations)
  "Keep the physical tree in sync with admitted access paths and ordering guarantees."
  (labels ((wrap-node (node kind expression)
             ;; Parents hold NODE by identity. Move the original operator and
             ;; its counters together so EXPLAIN can instrument both nodes.
             (let* ((child (copy-list node))
                    (map (query-plan-metadata plan))
                    (metadata (gethash node map)))
               (when metadata
                 (setf (gethash child map) metadata
                       (gethash node map) (make-plan-node-metadata)))
               (setf (first node) kind (rest node) (list expression child))))
           (downgrade-scan (node parent)
             (let ((relation (physical-scan-relation node registered-relations)))
               (unless (matching-physical-index-path node relation)
                 (setf (first node) :seq-scan
                       (cdddr node) nil)
                 (let ((metadata (gethash node (query-plan-metadata plan))))
                   (when metadata
                     (setf (plan-node-metadata-selection-rule metadata) :sequential-fallback)))
                 (let ((where (getf relation :fallback-where)))
                   (when where
                     ;; BUILD-SELECT-PLAN-TREE puts residual WHERE directly
                     ;; above the single scan. Replace it to avoid a second check.
                     (if (eq (first parent) :filter)
                         (setf (second parent) where)
                         (wrap-node node :filter where))))
                 (or (getf relation :fallback-order) t))))
           (visit (node &optional parent)
             (when (consp node)
               (if (member (first node) '(:index-scan :bitmap-heap-scan))
                   (downgrade-scan node parent)
                   (let ((fallback nil))
                     (dolist (child (physical-plan-node-children node))
                       (let ((result (visit child node)))
                         (when result (setf fallback result))))
                     (when (and fallback (eq (first node) :merge-join))
                       ;; An unordered replacement cannot feed the merge.
                       ;; Restore the equality test and discard its input sort.
                       (setf (first node) :nested-loop-join
                             (third node) (third (third node))))
                     ;; Sort keys can reference projected slots. Restore the sort
                     ;; at this scan's projection, including in rebased subplans.
                     (when (and (consp fallback) (eq (first node) :project))
                       (wrap-node node :sort fallback)
                       (return-from visit nil))
                     (when (and fallback (eq (first node) :limit) (fourth node))
                       ;; This LIMIT was built without a Sort because its input
                       ;; was ordered by the index. Restore top-N after DDL.
                       (setf (first node) :top-n
                             (rest node) (list (fourth node) (second node) (third node))))
                     fallback)))))
    (visit (query-plan-physical plan)))
  plan)

(defun call-with-admitted-select-plan (plan function &key partition-check execution-snapshot-p)
  "Call FUNCTION with the plan's registered relations after reconciling its access paths."
  (declare (dynamic-extent function partition-check))
  (let ((relations (getf (query-plan-prepared plan) :relations)))
    (if relations
        (with-registered-select-relations (registered relations partition-check)
          (reconcile-query-plan-access-paths plan registered)
          (if (and execution-snapshot-p (fresh-partition-snapshot-p registered))
              (with-statement-snapshot (snap (lambda (token) (statement-start token nil)))
                (funcall function registered))
              (funcall function registered)))
        (funcall function nil))))

(defvar *fresh-routine-statement-p* nil
  "True while the routine statement owns a fresh command snapshot.
A stable callee nested inside a volatile routine still retains its caller's horizon.")

(defmacro with-admitted-routine-select ((plan targets relations) plan-form &body body)
  "Repeat only the current SELECT if its partition descriptor changed.
The admission check ends before any row, STRICT check or routine effect."
  (let ((check (gensym "CHECK-")))
    `(with-partition-plan-retry (,check)
       (let* ((,plan ,plan-form)
              (,targets (getf (query-plan-prepared ,plan) :targets)))
         (call-with-admitted-select-plan
          ,plan (lambda (,relations) ,@body)
          :partition-check #',check :execution-snapshot-p *fresh-routine-statement-p*)))))
