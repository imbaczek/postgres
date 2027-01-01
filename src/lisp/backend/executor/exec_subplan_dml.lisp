;;;; Analyze mutation statements, bind routine targets and plan subqueries.
(in-package #:pg)

(defun refresh-dml-catalog-bindings (target)
  "Accept catalog changes for newly opened modes before validating prepared literals."
  (let* ((bindings *prepared-routine-bindings*)
         (relations (and bindings (prepared-routine-bindings-relations bindings)))
         (held-p (and relations (gethash target relations)
                      (prepared-virtual-relation-reads-held-p bindings)
                      (loop for reference being the hash-keys of relations using (hash-value observation)
                            always (if (eql reference target)
                                       (transaction-relation-access-held-p
                                        (table-admission-node (car observation)) t)
                                       (transaction-select-relation-held-p (car observation)))))))
    (unless held-p (accept-relation-catalog-changes))
    (refresh-prepared-routine-bindings)
    (and held-p (eq bindings *prepared-routine-bindings*))))

(defun bound-routine-dml-scope-table (reference table)
  "Expose stored column names without changing the physical DML row width."
  (if (view-relation-reference-p reference)
      (let* ((scope-table (copy-pg-class table))
             (attributes (view-relation-reference-attributes reference)))
        (setf (pg-class-columns scope-table)
              (map 'vector
                   (lambda (column)
                     (let ((copy (copy-pg-column column))
                           (attribute (assoc (pg-column-attnum column) attributes)))
                       (if attribute
                           (setf (pg-column-name copy) (second attribute))
                           (setf (pg-column-dropped-p copy) t))
                       copy))
                   (pg-class-columns table)))
        scope-table)
      table))

(defun resolve-bound-routine-dml-targets (ast table)
  "Use current names for assignment slots bound to definition-time attribute numbers."
  (let ((reference (getf ast :table)))
    (unless (view-relation-reference-p reference)
      (return-from resolve-bound-routine-dml-targets ast))
    (let ((attributes (view-relation-reference-attributes reference))
          (columns (pg-class-columns table)))
      (labels ((current-name (name)
                 (let ((attribute (find name attributes :test #'equal :key #'second)))
                   (unless attribute
                     (ereport "XX000" "unbound stored routine assignment column ~s" name))
                   (pg-column-name (aref columns (1- (first attribute))))))
               (remap-assignment (item)
                 (let ((copy (copy-list item)))
                   (setf (getf copy :column) (current-name (getf item :column)))
                   copy))
               (remap-assignments (items) (mapcar #'remap-assignment items)))
        (let ((copy (copy-list ast)))
          (when (getf ast :columns)
            (setf (getf copy :columns)
                  (unless (getf ast :default-values)
                    (mapcar #'current-name (getf ast :columns)))))
          (dolist (key '(:column-targets :sets))
            (when (getf ast key)
              (setf (getf copy key) (remap-assignments (getf ast key)))))
          (when (getf ast :arms)
            (setf (getf copy :arms)
                  (loop for raw in (getf ast :arms)
                        for arm = (copy-list raw)
                        do (case (getf arm :action)
                             (:update (setf (getf arm :sets) (remap-assignments (getf raw :sets))))
                             (:insert
                              (setf (getf arm :columns)
                                    (mapcar (lambda (item)
                                              (if (stringp item) (current-name item)
                                                  (remap-assignment item)))
                                            (getf raw :columns)))))
                        collect arm)))
          (when (getf (getf ast :on-conflict) :sets)
            (let ((conflict (copy-list (getf ast :on-conflict))))
              (setf (getf conflict :sets) (remap-assignments (getf conflict :sets))
                    (getf copy :on-conflict) conflict)))
          copy)))))

(defun analyze-merge-insert-action (arm table scope)
  "Prepare a single MERGE INSERT row with the ordinary INSERT assignment rules."
  (unless (getf arm :default-values)
    (let* ((values (getf arm :values))
           (columns (pg-class-columns table))
           (names (getf arm :columns))
           (targets (if names
                        (mapcar (lambda (item) (if (stringp item) (list :column item) item)) names)
                        (loop for column across columns
                              unless (pg-column-dropped-p column)
                                collect (list :column (pg-column-name column))))))
      (unless names
        (when (> (length values) (length targets))
          (ereport "42601" "INSERT has mismatched target and expression counts"))
        (setf targets (subseq targets 0 (length values))))
      (multiple-value-bind (attnums rows)
          (analyze-indirect-insert (list :column-targets targets :rows (list values)) table columns scope)
        (setf (getf arm :attnums) attnums
              (getf arm :values) (first rows)))))
  arm)

(defun analyze-merge-arms (ast target-scope source-scope scope table scope-table)
  "Resolve each WHEN arm in its SQL namespace, preserving physical slot offsets."
  (let ((source-only (extend-dml-source-scope (make-select-scope) source-scope
                                              (select-scope-width target-scope)))
        (qualifier (or (getf ast :alias) (pg-class-name table))))
    (loop for raw in (getf ast :arms)
          for arm-scope = (ecase (getf raw :match)
                            (:matched scope)
                            (:not-matched-by-source target-scope)
                            (:not-matched-by-target source-only))
          for arm = (copy-list raw)
          for condition = (getf raw :condition)
          do (when condition
               (setf (getf arm :condition) (analyze-boolean-operand condition arm-scope "WHEN")))
             (case (getf arm :action)
               (:insert (setf arm (analyze-merge-insert-action arm table arm-scope)))
               (:update
                (setf (getf arm :sets)
                      (sort (analyze-dml-update-assignments (getf raw :sets) table arm-scope
                                                            qualifier scope-table)
                            #'< :key (lambda (item) (pg-column-attnum (car item)))))))
          collect arm)))

(defun disposable-dml-rows (ast table)
  "Keep syntax intact when a partition admission retry could analyze it
again. A VALUES list may read a parent through a subquery, a function
or an omitted column's default, even for an ordinary target."
  (when (and *disposable-insert-rows*
             (eq (getf ast :rows) *disposable-insert-rows*)
             (null (pg-class-partitioning table))
             (notany (lambda (key) (getf ast key)) '(:with :on-conflict :returning :column-targets))
             (notany #'pg-column-default-expression (pg-class-columns table))
             (every (lambda (row)
                      (every (lambda (item) (and (consp item) (eq (first item) :const))) row))
                    *disposable-insert-rows*))
    *disposable-insert-rows*))

(defun analyze-dml-subqueries (ast &key deparse-p defer-inference-p)
  (when (eq (getf ast :type) :merge)
    (when (getf ast :with-recursive)
      (ereport "42601" "WITH RECURSIVE is not supported for MERGE statement"))
    (validate-merge-when-clauses (getf ast :arms)))
  (let ((prepared
          (with-write-lock
            (let* ((*reuse-prepared-select-relation-locks-p*
                     (unless deparse-p (refresh-dml-catalog-bindings (getf ast :table))))
                   (table (resolve-table-or-error (getf ast :table) (not (eq (getf ast :type) :merge))))
                   (*disposable-insert-rows* (disposable-dml-rows ast table))
                   (scope-table (bound-routine-dml-scope-table (getf ast :table) table))
                   (ast (resolve-bound-routine-dml-targets ast table))
                   (columns (pg-class-columns table))
                   (*select-outer-scope* nil)
                   (*select-cte-environment* nil)
                   (*select-cte-level* 1)
                   (definitions (prepare-with-definitions (getf ast :with) (getf ast :with-recursive)))
                   (*select-analysis-frame*
                     (list :parent nil :descriptors (make-array 0 :adjustable t :fill-pointer 0)
                           :group-keys nil :kind :dml :inside-input nil))
                   (*select-aggregate-analysis* *select-analysis-frame*)
                   (*select-sublinks-allowed-p* t)
                   (*select-sublinks* nil)
                   (*select-set-functions-allowed-p* nil)
                   (*inside-aggregate-input-p* nil)
                   (*aggregate-order-mode* nil)
                   (base-scope (if (eq (getf ast :type) :insert) (make-select-scope)
                                   (make-base-select-scope (getf ast :table) (getf ast :alias) scope-table table)))
                   (dml-source (when (getf ast :dml-source)
                                 (prepare-dml-source (getf ast :dml-source) base-scope)))
                   (scope (extend-dml-source-scope base-scope dml-source (length columns)))
                   (merge-p (eq (getf ast :type) :merge))
                   (merge-on (when merge-p
                               (analyze-boolean-operand (getf ast :on) scope "JOIN/ON")))
                   (rows nil) (sets nil) (attnums nil) (targets nil)
                   (source nil) (source-assignments nil) (indirect-input-rows nil)
                   (where (when (getf ast :where)
                            (analyze-boolean-operand (getf ast :where) scope "WHERE")))
                   (returning-identities (when (getf ast :returning) (make-array 3 :initial-element nil)))
                   (early-returning (when (or merge-p (eq (getf ast :type) :update))
                                      (prepare-dml-returning ast scope-table dml-source returning-identities table)))
                   (merge-arms (when merge-p
                                 (analyze-merge-arms ast base-scope dml-source scope table scope-table))))
              (labels ((check-arity (width explicit)
                         (when (or (> width (length attnums))
                                   (and explicit (< width (length attnums))))
                           (ereport "42601" "INSERT has mismatched target and expression counts"))
                         (unless explicit (setf attnums (subseq attnums 0 width)))))
                (when (getf ast :column-targets)
                  (multiple-value-setq (attnums rows source source-assignments indirect-input-rows)
                    (analyze-indirect-insert ast table columns scope))
                  (dolist (item source-assignments) (push item targets)))
                (when (and (eq (getf ast :type) :insert) (not (getf ast :column-targets)))
                  (let ((names (getf ast :columns)))
                    (when (and names (/= (length names)
                                         (length (remove-duplicates names :test #'string=))))
                      (ereport "42701" "column specified more than once"))
                    (setf attnums (if names
                                      (mapcar (lambda (name) (pg-column-attnum (resolve-column-or-error table name))) names)
                                      (loop for column across columns
                                            unless (pg-column-dropped-p column)
                                              collect (pg-column-attnum column))))
                    (cond
                      ((getf ast :source)
                       (setf source (prepare-select-internal
                                     (list* :defer-set-output t (getf ast :source)) nil))
                       (let ((outputs (getf source :targets)))
                         (check-arity (length outputs) names)
                         (setf source-assignments
                               (loop for target in outputs for attnum in attnums for slot from 1
                                     for column = (aref columns (1- attnum))
                                     for item = (list :expr
                                                      (analyze-insert-select-assignment
                                                       target column slot scope
                                                       (getf source :set-operation)))
                                     do (push item targets)
                                     collect item))))
                      ((getf ast :default-values) (setf rows (list nil) attnums nil))
                      (t
                       (let ((raw-rows (getf ast :rows)))
                         (check-arity (length (first raw-rows)) names)
                         (setf rows (analyze-insert-values-rows raw-rows attnums columns scope)))))))
                (setf sets (analyze-dml-update-assignments
                            (getf ast :sets) table scope (or (getf ast :alias) (pg-class-name table)) scope-table))
                (dolist (assignment sets) (push (list :expr (cdr assignment)) targets)))
              (let* ((conflict (when (getf ast :on-conflict)
                                 (progn (setf (getf *select-analysis-frame* :kind) :on-conflict)
                                        (prepare-on-conflict table (getf ast :on-conflict) (getf ast :alias)
                                                             scope-table (or deparse-p defer-inference-p)))))
                     (returning (if (or merge-p (eq (getf ast :type) :update))
                                    early-returning
                                    (prepare-dml-returning ast scope-table dml-source returning-identities table))))
                (list :dml-type (getf ast :type) :ctes definitions :sublinks (nreverse *select-sublinks*) :table table :columns columns :scope scope
                      :source-relations (loop for child in (list source dml-source)
                                              when child collect (list :subquery-prepared child))
                      :relations nil :where where :only (getf ast :only)
                      :on merge-on :arms merge-arms :returning-identities returning-identities
                      :targets (nreconc targets (append (getf conflict :targets) returning))
                      :returning returning :conflict conflict
                      :rows rows :sets (sort sets #'< :key (lambda (item) (pg-column-attnum (car item)))) :attnums attnums
                      :insert-source source :insert-source-plan nil :source-assignments source-assignments
                      :indirect-input-rows indirect-input-rows
                      :dml-source dml-source :dml-source-plan nil :dml-one-time-quals nil :dml-row-where nil))))))
    (clear-query-analysis-contexts prepared)
    (if deparse-p prepared (prepare-dml-column-defaults prepared ast))))

(defun analyze-bound-routine-dml (statement)
  "Bind the mutation target and all referenced query objects at routine definition time."
  (multiple-value-bind (prepared bound relations attributes sequences routines)
      (analyze-persistent-query statement :sql-routine-body
                                #'analyze-dml-subqueries #'routine-dml-attribute-dependencies)
    (let* ((table (getf prepared :table))
           (oid (pg-class-oid table))
           (columns (pg-class-columns table))
           (target-attributes
             (loop for (relation attnum) in attributes
                   for column = (when (= oid relation) (aref columns (1- attnum)))
                   when column collect (list attnum (pg-column-name column) (pg-column-type column)
                                             (pg-column-typmod column)))))
      (setf (getf bound :table)
            (make-view-relation-reference :oid oid :name (sql-relation-base-name (getf bound :table))
                                          :attributes target-attributes))
      (unless (getf bound :alias)
        (setf (getf bound :alias) (sql-relation-base-name (getf bound :table))))
      ;; The input slots of an implicit INSERT are fixed at definition time.
      (when (and (eq (getf bound :type) :insert) (null (getf bound :columns)))
        (setf (getf bound :columns)
              (mapcar (lambda (attnum) (pg-column-name (aref columns (1- attnum))))
                      (getf prepared :attnums))))
      (loop for raw in (getf bound :arms)
            for arm in (getf prepared :arms)
            when (and (eq (getf raw :action) :insert) (null (getf raw :columns)))
              do (setf (getf raw :columns)
                       (mapcar (lambda (attnum) (pg-column-name (aref columns (1- attnum))))
                               (getf arm :attnums))))
      (values prepared bound (adjoin oid relations :test #'eql) attributes sequences routines))))

(defun routine-dml-attribute-dependencies (prepared)
  "Collect read and written column identities for a stored DML statement."
  (let* ((oid (pg-class-oid (getf prepared :table)))
         (target-attnums (append (getf prepared :attnums)
                                 (loop for arm in (getf prepared :arms)
                                       append (getf arm :attnums)
                                       append (mapcar (lambda (item) (pg-column-attnum (car item)))
                                                      (getf arm :sets)))
                                 (mapcar (lambda (item) (pg-column-attnum (car item))) (getf prepared :sets))
                                 (mapcar (lambda (item) (pg-column-attnum (car item)))
                                         (getf (getf prepared :conflict) :sets)))))
    ;; The joined DML source projects every input slot for execution. The
    ;; enclosing DML expressions identify the slots the SQL actually reads.
    (let ((source (getf prepared :dml-source))
          (inference (getf (getf prepared :conflict) :inference))
          (predicate (getf (getf prepared :conflict) :arbiter-predicate)))
      (when (or source inference)
        (setf prepared (copy-list prepared)))
      (dolist (element inference)
        (push (list :expr (first element)) (getf prepared :targets)))
      (when predicate
        (setf (getf prepared :targets)
              (cons (list :expr predicate) (getf prepared :targets))))
      (when source
        (setf (getf prepared :source-relations)
              (mapcar (lambda (relation)
                        (if (eq source (getf relation :subquery-prepared))
                            (let ((query (copy-list source)))
                              (setf (getf query :targets) nil)
                              (list :subquery-prepared query))
                            relation))
                      (getf prepared :source-relations)))))
    (remove-duplicates
     (append (loop for attnum in target-attnums
                   for column = (aref (getf prepared :columns) (1- attnum))
                   collect (list oid attnum (pg-column-type column) (or (pg-column-typmod column) -1)))
             (view-query-attribute-dependencies prepared t))
     :test #'equal)))

(defun plan-dml-subqueries (prepared &aux (*select-planning-depth* (1+ *select-planning-depth*))
                                       (*trigram-planning-context* :mutable))
  ;; Joined sources and CTEs can be guarded by the enclosing DML predicate.
  (setf prepared (include-dml-routine-partition-reads prepared))
  (plan-query-ctes prepared)
  (when (getf prepared :insert-source)
    (setf (getf prepared :insert-source-plan)
          (plan-prepared-select (getf prepared :insert-source))))
  (when (getf prepared :dml-source)
    (setf (getf prepared :dml-source-plan) (plan-prepared-select (getf prepared :dml-source))))
  (let ((assignments (remove-if-not (lambda (descriptor)
                                      (eq (sql-subplan-kind descriptor) :multi-assignment))
                                    (getf prepared :sublinks))))
    (plan-expression-subqueries prepared)
    (when assignments
      (setf (getf prepared :correlated-set-subplans)
            (remove-if-not #'sql-subplan-depths assignments))))
  (prepare-joined-dml-qualifications prepared))

(defun prepare-dml-subqueries (ast &key defer-inference-p)
  "Validate DML through a single path. Parse can describe RETURNING before
Bind has parameter values for ON CONFLICT index inference."
  (plan-dml-subqueries (analyze-dml-subqueries ast :defer-inference-p defer-inference-p)))
