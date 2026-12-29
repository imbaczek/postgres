;;;; exec_subplan_dml.lisp -- statement-owned subqueries in mutation expressions.
(in-package #:pg)

(defun raw-query-sublinks-p (form)
  (and (consp form)
       (or (eq (first form) :sublink)
           (raw-query-sublinks-p (car form))
           (raw-query-sublinks-p (cdr form)))))

(defun analyze-subquery-assignment (expression column &key subscript-p assignment-type)
  (let ((source (expr-type expression))
        (target (pg-column-type column))
        (typmod (pg-column-typmod column)))
    (when (in-unknown-constant-p expression)
      (setf expression (coerce-in-constant expression target (if (eq target :interval) typmod -1))
            source target))
    (unless (sql-assignment-coercion-p source target)
      (when subscript-p
        (ereport "42804" "subscripted assignment to \"~a\" requires type ~a but expression is of type ~a"
                 (pg-column-name column) (sql-type-display-name target) (sql-type-display-name source)
                 :hint "You will need to rewrite or cast the expression."))
      (ereport "42804" "column \"~a\" is of type ~a but expression is of type ~a"
               (pg-column-name column)
               (sql-type-display-name target) (sql-type-display-name source)))
    (list* :assignment expression (or assignment-type (list :type target :typmod typmod)))))

(defvar *disposable-insert-rows* nil
  "Exact VALUES list returned by the uncached simple parser for immediate execution.
Prepared, tracked, caller-supplied and nested statements do not own this list.")

(defun integer-input-properties (value)
  (ecase (sql-integer-literal-type value)
    (:int4 '(:type :int4 :typmod -1))
    (:int8 '(:type :int8 :typmod -1))
    (:numeric '(:type :numeric :typmod -1))))

(defun analyze-insert-values-input (raw scope)
  "Share immutable metadata for bare integer VALUES inputs. General expression
analysis needs writable constant properties for casts and annotations, but
these leaves go directly to assignment coercion with their original SQL type."
  (cond ((eq (first raw) :default) :default)
        ((and (eq (first raw) :const) (integerp (second raw)))
         (list* :const (second raw)
                (integer-input-properties (second raw))))
        ;; Assignment immediately replaces an unknown literal with a typed
        ;; constant. Only view analysis needs an intermediate source mapping.
        ((and (in-unknown-constant-p raw) (null (cddr raw))
              (null *view-constant-sources*))
         raw)
        (t (analyze-common-type-input raw scope t))))

(defun analyze-insert-values-row (row destinations scope)
  "Analyze every input before resolving bare parameters against the destination.
Reuse only the private input list. Each assignment owns its expression
node. Integer inputs and column destinations share read-only metadata
with other inputs and destinations of the same kind, respectively."
  (let ((inputs (mapcar (lambda (raw)
                          (analyze-insert-values-input raw scope))
                        row)))
    (loop for raw in row
          for cell on inputs
          for (column . assignment-type) in destinations
          unless (eq (car cell) :default)
            do (setf (car cell)
                     (analyze-subquery-assignment
                      (or (car cell)
                          (resolve-deferred-query-parameter raw (pg-column-type column) scope))
                      column :assignment-type assignment-type)))
    inputs))

(defun analyze-owned-insert-literal (input column assignment-type)
  "Reuse a private constant when assignment cannot change its value or fail.
Quoted inputs still run through type input during analysis. Keep narrowing
and possible truncation in the executor to preserve row error order."
  (let* ((value (second input))
         (target (pg-column-type column))
         (direct
           (if (integerp value)
               (case target
                 (:int2 (typep value '(signed-byte 16)))
                 (:int4 (typep value '(signed-byte 32)))
                 (:int8 (typep value '(signed-byte 64))))
               (case target
                 ((:int2 :int4 :int8 :bool :uuid :text) t)
                 (:varchar (let ((limit (sql-varchar-typmod-length (pg-column-typmod column))))
                             (or (eq value +null+) (not limit) (<= (length value) limit))))))))
    (cond (direct
           (unless (integerp value)
             (setf (second input) (cast-sql-text-literal value target -1)))
           (setf (cddr input) assignment-type)
           input)
          (t
           (when (integerp value)
             (setf (cddr input) (integer-input-properties value)))
           (analyze-subquery-assignment input column :assignment-type assignment-type)))))

(defun analyze-owned-insert-row (row destinations scope)
  "Bare literals need no parameter resolution before assignment. Keep the
two-pass analyzer for the entire row when any input needs that step."
  (if (every (lambda (item)
               (and (eq (first item) :const) (null (cddr item))
                    (or (integerp (second item)) (in-unknown-constant-p item))))
             row)
      (loop for cell on row
            for (column . assignment-type) in destinations
            do (setf (car cell) (analyze-owned-insert-literal (car cell) column assignment-type))
            finally (return row))
      (analyze-insert-values-row row destinations scope)))

(defun analyze-insert-values-rows (raw-rows attnums columns scope)
  "Keep assignments in row order for both execution and expression walks."
  (let* ((destinations (loop for attnum in attnums
                             for column = (aref columns (1- attnum))
                             collect (list column :type (pg-column-type column)
                                                  :typmod (pg-column-typmod column))))
         (width (length attnums))
         (owned (and (cdr raw-rows) (eq raw-rows *disposable-insert-rows*)
                     (not *view-constant-sources*) (not *persistent-expression-context*))))
    (loop for cell on raw-rows
          for row = (car cell)
          do (unless (= (length row) width)
               (ereport "42601" "VALUES lists must all be the same length"))
          if owned do (setf (car cell) (analyze-owned-insert-row row destinations scope))
            else collect (analyze-insert-values-row row destinations scope) into analyzed
          finally (return (if owned raw-rows analyzed)))))

(defun analyze-dml-set-subquery (source width scope)
  "Analyze a SET subquery once and expose its typed fields in output order."
  (unless *select-sublinks-allowed-p*
    (ereport "0A000" "subqueries are not allowed in this expression"))
  (let* ((prepared (prepare-select-internal (third source) scope))
         (targets (getf prepared :targets))
         (descriptor (make-sql-subplan :kind :multi-assignment :prepared prepared)))
    (unless (= width (length targets))
      (ereport "42601" "number of columns does not match number of values"))
    (push descriptor *select-sublinks*)
    (loop for target in targets
          for index from 0
          collect (list :resolved-input
                        (annotate-expression-collation
                         (list :subplan descriptor :type (getf target :type)
                               :typmod (getf target :typmod) :output-index index)
                         (expr-collation (set-operation-collation-input target)) nil)))))

(defun analyze-ordered-set-input (item scope)
  (let ((raw (getf item :expr)))
    (if (eq (first raw) :default)
        item
        (list* :resolved-input (analyze-common-type-input raw scope t) item))))

(defun expand-dml-set-sources (items scope)
  "Resolve SET inputs in SQL order, before coercing them to destination columns."
  (unless (some (lambda (item) (getf item :row-set-width)) items)
    (return-from expand-dml-set-sources items))
  (let ((expanded nil))
    (loop while items
          for item = (pop items)
          for width = (getf item :row-set-width)
          do (if (null width)
                 (push (analyze-ordered-set-input item scope) expanded)
                 (let* ((query (getf item :row-set-query))
                        (inputs
                          (if query
                              (analyze-dml-set-subquery query width scope)
                              (loop for field in (getf item :row-set-fields)
                                    append (if (eq (first field) :whole-row)
                                               (loop for target in (qualified-star-targets (second field) scope)
                                                     collect (list :resolved-input (getf target :expr)))
                                               (list (analyze-ordered-set-input (list :expr field) scope)))))))
                   (unless (= width (length inputs))
                     (ereport "42601" "number of columns does not match number of values"))
                   (push (append item (first inputs)) expanded)
                   (dolist (input (rest inputs))
                     (push (append (pop items) input) expanded)))))
    (nreverse expanded)))

(defun analyze-update-inputs (items scope)
  "Analyze SET inputs before destination columns or subscripts can resolve bare parameters."
  (loop for item in items
        for raw = (getf item :expr)
        unless (eq (first raw) :default)
          collect (let ((input (getf item :resolved-input :unresolved)))
                    (cons item (if (eq input :unresolved)
                                   (analyze-common-type-input raw scope t)
                                   input)))))

(defun coerce-update-input (item inputs scope column &key subscript-p)
  (let ((raw (getf item :expr)))
    (if (eq (first raw) :default)
        :default
        (let ((assignment
                (analyze-subquery-assignment
                 (or (cdr (assoc item inputs :test #'eq))
                     (resolve-deferred-query-parameter raw (pg-column-type column) scope))
                 column :subscript-p subscript-p))
              (position (getf item :set-position)))
          (if position
              (nconc assignment (list :set-position position))
              assignment)))))

(defun analyze-subscript-assignments (items column scope reference coerce-input)
  "Build nested assignments over REFERENCE, coercing each source to its destination."
  (when (> (length items) 512)
    (ereport "54000" "too many subscript assignments to one column"))
  (let* ((type (pg-column-type column))
         (typmod (pg-column-typmod column))
         (element (if (eq type :jsonb) :jsonb (sql-array-element-type type)))
         (element-column (copy-pg-column column))
         (base (analyze-expr reference scope)))
    (unless element
      (ereport "42804" "cannot subscript type ~a because it does not support subscripting"
               (sql-type-display-name type)))
    (setf (pg-column-type element-column) element)
    (dolist (item items base)
      (let ((slice (getf item :slice)))
        (when (eq (first (getf item :expr)) :default)
          (ereport "0A000" "cannot set an array element to DEFAULT"))
        (if slice
            (let ((target (analyze-array-slice (list :array-slice reference slice) scope)))
              (setf base (list :array-slice-assign base (third target)
                               (funcall coerce-input item column) :type type :typmod typmod)))
            (let ((target (analyze-array-subscript
                           (list :array-subscript reference (getf item :indices)) scope)))
              (setf base (list :array-assign base (third target)
                               (funcall coerce-input item element-column)
                               :type type :typmod typmod))))))))

(defun analyze-subscript-update-assignments (items inputs column scope qualifier)
  "Build nested subscript updates while input expressions read the old row."
  (analyze-subscript-assignments
   items column scope (list :column qualifier (pg-column-name column))
   (lambda (item destination)
     (coerce-update-input item inputs scope destination :subscript-p t))))

(defun constrain-varchar-array-assignment (array typmod)
  "Apply varchar assignment length to every non-NULL element, preserving array bounds."
  (let ((elements (sql-array-elements array))
        (adjusted nil))
    (loop for item across elements for index from 1
          when (zerop (logand index 4095)) do (check-for-interrupts)
            unless (eq item +null+)
              do (let ((value (sql-varchar-assignment-value item typmod)))
                   (unless (eq item value)
                     (unless adjusted (setf adjusted (copy-seq elements)))
                     (setf (aref adjusted (1- index)) value))))
    (if adjusted
        (let ((copy (copy-sql-array array)))
          (setf (sql-array-elements copy) adjusted)
          copy)
        array)))

(defun check-bit-assignment-width (value type typmod)
  "Check the destination width without applying an explicit cast's padding or truncation."
  (unless (eq value +null+)
    (ecase type
      (:bit
       (unless (= (length value) typmod)
         (ereport "22026" "bit string length ~d does not match type bit(~d)"
                  (length value) typmod)))
      (:varbit
       (when (> (length value) typmod)
         (ereport "22001" "bit string too long for type bit varying(~d)" typmod))))))

(defun coerce-dml-assignment-value (input source target typmod &optional interval-literal-p)
  "Apply the destination's assignment rules to an input datum."
  (let ((value (pg.sql-runtime:sql-cast-value input source target
                                              (if (member target '(:varchar :varchar-array :bit :bit-array :varbit :varbit-array)) -1 typmod)
                                              interval-literal-p)))
    (cond ((eq value +null+) +null+)
          ((eq target :varchar) (sql-varchar-assignment-value value typmod))
          ((and (member target '(:bit :varbit)) (plusp typmod))
           (check-bit-assignment-width value target typmod)
           value)
          ((and (member target '(:bit-array :varbit-array)) (plusp typmod))
           (let ((element-type (sql-array-element-type target)))
             (loop for item across (sql-array-elements value)
                   for index from 0
                   when (zerop (logand index 4095)) do (check-for-interrupts)
                     do (check-bit-assignment-width item element-type typmod)))
           value)
          ((and (eq target :varchar-array) (>= typmod 4))
           (constrain-varchar-array-assignment value typmod))
          (t value))))

(defun coerce-subquery-assignment-value (expression input-value)
  (coerce-dml-assignment-value input-value (expr-type (second expression))
                               (expr-type expression) (expr-typmod expression)))

(defun eval-subquery-assignment (expression environment)
  (coerce-subquery-assignment-value expression (eval-expr (second expression) environment)))

(defun row-assignment-input (expression)
  "Fold a direct integer cast only when destination coercion performs the same conversion."
  (let ((target (expr-type expression))
        (input (second expression)))
    (if (and (eq (first input) :cast)
             (eq (first (second input)) :col)
             (member target '(:int2 :int4 :int8))
             (eq (expr-type input) target)
             (member (expr-type (second input)) '(:int2 :int4 :int8 :text :varchar)))
        (second input)
        input)))

(defun bind-row-assignment (expression)
  "Prepare a repeated assignment over a projected or materialized row.
EVAL-SUBQUERY-ASSIGNMENT resolves type metadata on each call. Bind it once
here. Only fold a direct cast to the destination integer type, where the
assignment performs the same conversion. Widening trusts the declared
width of stored integers. Other explicit casts retain their own typmod
and run before the destination coercion."
  (let* ((target (expr-type expression))
         (typmod (expr-typmod expression))
         (value (row-assignment-input expression))
         (source (expr-type value)))
    (if (eq (first value) :col)
        (let ((slot (1- (second value))))
          (lambda (row) (coerce-dml-assignment-value (aref row slot) source target typmod)))
        (lambda (row) (coerce-dml-assignment-value (eval-expr value row) source target typmod)))))

(defun prepare-dml-returning (ast table &optional source row-identities (whole-row-table table))
  (when (getf ast :returning)
    (let* ((base (make-base-select-scope (getf ast :table) (getf ast :alias) table whole-row-table))
           (width (length (pg-class-columns table)))
           (scope (extend-dml-source-scope base source (* 3 width)))
           (system-columns (select-scope-system-column-relations scope))
           (merge-p (eq (getf ast :type) :merge))
           (columns (if merge-p
                        (append (nthcdr (length (select-scope-columns base)) (select-scope-columns scope))
                                (select-scope-columns base))
                        (select-scope-columns scope)))
           (*merge-returning-action-slot*
             (and merge-p (cons *select-cte-level* (1+ (select-scope-width scope)))))
           (options (getf ast :returning-options))
           (old-kind (getf *select-analysis-frame* :kind)))
      (when row-identities
        (setf (aref row-identities 0)
              (select-relation-identity (first (select-scope-relations base)))))
      (loop for kind in '(:old :new)
            for index from 1
            for offset in (list width (* 2 width))
            for implicit in '("old" "new")
            for explicit = (getf options kind)
            for name = (or explicit implicit)
            for collision = (find name (select-scope-relations scope)
                                  :key #'select-relation-qualifier :test #'equal)
            do (when (and explicit collision)
                 (ereport "42712" "table name ~s specified more than once" name))
               (unless collision
                 (let ((identity (when row-identities (make-select-source-identity))))
                   (when row-identities (setf (aref row-identities index) identity))
                   (setf scope
                         (extend-select-scope
                          scope (make-select-relation
                                 :name (pg-class-name table) :alias name :table table
                                 :whole-row-table whole-row-table
                                 :identity identity :offset offset :width width))))))
      ;; OLD/NEW remain qualified-only; the current row and sources expand bare *.
      (setf (select-scope-columns scope) columns
            (select-scope-system-column-relations scope) system-columns
            (select-scope-width scope) (+ (* 3 width) (if source (select-scope-width (getf source :scope)) 0)))
      (unwind-protect
           (progn
             (setf (getf *select-analysis-frame* :kind) :returning)
             (let* ((deferred nil)
                    (targets
                      (loop for target in (expand-select-targets (getf ast :returning) scope)
                            for raw = (getf target :expr)
                            collect (if (and *query-parameter-types* (not (getf target :type))
                                             (untyped-query-parameter-p raw))
                                        (progn
                                          (push raw deferred)
                                          (analyze-target target scope
                                                          (list :parameter (second raw) :type :text :typmod -1)))
                                        (analyze-expanded-target target scope)))))
               (dolist (raw (nreverse deferred))
                 (resolve-deferred-query-parameter raw :text scope))
               (unless targets (ereport "42601" "RETURNING must have at least one column"))
               (when (some (lambda (target)
                             (analyzed-expression-contains-set-p (getf target :expr))) targets)
                 (ereport "0A000" "set-returning functions are not allowed in RETURNING"))
               targets))
        (setf (getf *select-analysis-frame* :kind) old-kind)))))

(defvar *dml-returning-spool* nil)

(defvar *dml-returning-receiver* nil)

(defvar *dml-returning-spool-projector* nil
  "The owned spool and its row projection, scoped to a routine result.")

(defvar *dml-returning-live-receiver* nil
  "Owned spool and receiver called with NIL for its descriptor, then each row.")

(defvar *dml-returning-spool-limit* nil
  "The owned spool and maximum retained rows, or NIL for full retention.")

(defun send-dml-returning-description (stream targets)
  ;; Extended Execute sends rows without a RowDescription; clients may Describe
  ;; the bound portal separately.
  (when (and targets (not *dml-returning-spool*) (not *select-suppress-description*))
    (send-row-description stream (mapcar #'target->result-column targets))))

(defun call-with-dml-returning-spool (targets function)
  ;; A deferred receiver borrows the caller's spool, including on error; the
  ;; caller retains its temporary-file scope and remains responsible for
  ;; closing it. Otherwise own a local spool for the ordinary command.
  (let ((borrowed-p (and targets *dml-returning-receiver*)))
    (when (and borrowed-p (null *dml-returning-spool*))
      (error "deferred RETURNING requires a caller-owned spool"))
    (let ((*dml-returning-spool*
            (when targets
              (if borrowed-p *dml-returning-spool* (make-compact-query-row-spool)))))
      (unwind-protect
           (progn
             (when (and targets (eq (car *dml-returning-live-receiver*) *dml-returning-spool*))
               (funcall (cdr *dml-returning-live-receiver*) nil targets))
             (funcall function))
        (unless borrowed-p
          (when *dml-returning-spool*
            (close-query-row-spool *dml-returning-spool*)))))))

(defun returning-row-presence (identities old-values old-table new-values new-table)
  "OLD and NEW may refer to different heaps. Omit an absent row or an
alias hidden by another name, leaving existing joined sources intact."
  (flet ((present (index values table)
           (let ((id (svref identities index)))
             (if (and values id) (table-row-presence id table *partition-routing*) #()))))
    (concatenate 'simple-vector (or *query-row-presence* #())
                 (present 0 t (if new-values new-table old-table))
                 (present 1 old-values old-table)
                 (present 2 new-values new-table))))

(defun emit-dml-returning (stream targets values &key old-values (new-values values) (source-values #())
                                                   action row-identities old-table new-table partition-slots)
  ;; Evaluate against the mutation's row now, while its original snapshot is active.
  ;; Portals buffer until command completion. A procedural receiver keeps rows
  ;; already emitted if the statement later fails and its caller catches the error.
  (when targets
    (let* ((old-values (partition-parent-row partition-slots old-values))
           (new-values (partition-parent-row partition-slots new-values))
           (values (if partition-slots (or new-values old-values) values))
           (width (length values))
           (nulls (make-array width :initial-element +null+))
           (environment (concatenate 'vector values (or old-values nulls) (or new-values nulls) source-values
                                     (when action (list action))))
           (*query-row-presence*
             (if row-identities
                 (returning-row-presence row-identities old-values old-table new-values new-table)
                 *query-row-presence*))
           (row (call-with-dml-expression-evaluation
                 (lambda () (make-select-result-row environment nil targets)))))
      (if *dml-returning-spool*
          (if (eq (car *dml-returning-live-receiver*) *dml-returning-spool*)
              (funcall (cdr *dml-returning-live-receiver*) (car row) targets)
              (let ((projector (when (eq (car *dml-returning-spool-projector*) *dml-returning-spool*)
                                 (cdr *dml-returning-spool-projector*))))
                (unless (and (eq (car *dml-returning-spool-limit*) *dml-returning-spool*)
                             (>= (query-row-spool-count *dml-returning-spool*)
                                 (cdr *dml-returning-spool-limit*)))
                  (query-row-spool-append
                   *dml-returning-spool*
                   (if projector
                       (funcall projector (car row) targets)
                       (copy-query-sort-value (car row)))))))
          (send-select-row stream row targets)))))

(defvar *dml-statement-observation* nil
  "Observation owning the current DML command's affected-row count.")

(defun finish-dml-command (stream targets tag &optional row-count)
  ;; Like FillPortalStore for PORTAL_ONE_RETURNING, finish all mutations before
  ;; publishing rows; a later statement error must not expose partial results.
  (check-for-interrupts)
  (when (and row-count *dml-statement-observation*)
    (setf (statement-observation-rows *dml-statement-observation*) row-count))
  (when (and targets *dml-returning-spool*)
    (query-row-spool-seal *dml-returning-spool*)
    ;; The receiver gets the sealed spool and command tag after the mutations.
    ;; Its handoff remains provisional until outer execution finishes. The
    ;; portal later reports its own per-fetch count; without a receiver, publish
    ;; rows and the command tag here. The caller owns cleanup on errors.
    (when *dml-returning-receiver*
      (funcall *dml-returning-receiver* *dml-returning-spool* targets tag row-count)
      (return-from finish-dml-command (values)))
    (unless *select-suppress-description*
      (send-row-description stream (mapcar #'target->result-column targets)))
    (call-with-select-row-batch
     stream targets t
     (lambda (emit emit-run)
       (declare (ignore emit-run))
       (map-query-row-spool *dml-returning-spool*
                            (lambda (values index)
                              (check-for-interrupts)
                              (funcall emit values index))))))
  (values (send-command-complete stream tag) row-count))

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

(defun analyze-insert-select-assignment (target column slot scope set-operation-p &key subscript-p)
  "Apply destination coercion while preserving the source projection's parameter semantics."
  (let* ((output (getf target :expr))
         (parameter (pending-common-type-parameter output))
         (type (pg-column-type column)))
    ;; A projected CollateExpr remains UNKNOWN in C; assignment can
    ;; supply an I/O conversion only when the destination is a string.
    (when (and (not set-operation-p)
               (eq (first output) :const)
               (getf (cddr output) :pending-collated-arm-occurrence)
               (not (eq (sql-type-category type) :string)))
      (ereport "XX000" "failed to find conversion function from unknown to ~a"
               (sql-type-display-name type)))
    (analyze-subquery-assignment
     (cond (parameter (resolve-deferred-query-parameter parameter type scope))
           ((in-unknown-constant-p output) (copy-tree output))
           (t (projected-target-ref target slot)))
     column :subscript-p subscript-p)))

(defun group-insert-column-targets (table targets)
  "Group input slots by attribute, preserving the order of partial assignments."
  (let ((groups nil))
    (loop for target in targets for slot from 0
          for name = (getf target :column)
          for column = (resolve-column-or-error table name)
          for attnum = (pg-column-attnum column)
          for group = (assoc attnum groups)
          for partial = (or (getf target :slice) (getf target :indices) (getf target :field))
          do (when (and group (or (not partial) (not (second (second group)))))
               (ereport "42701" "column \"~a\" specified more than once" name))
             (let ((entry (list* slot partial (copy-list target))))
               (if group
                   (push entry (cdr group))
                   (push (list attnum entry) groups))))
    (loop for group in (nreverse groups)
          collect (cons (car group) (nreverse (cdr group))))))

(defun reject-dml-field-assignment (field column raw)
  "Report assignment to a field of an admitted scalar storage type."
  (when (eq (first raw) :default)
    (ereport "0A000" "cannot set a subfield to DEFAULT"))
  (ereport "42804" "cannot assign to field \"~a\" of column \"~a\" because its type ~a is not a composite type"
           field (pg-column-name column) (sql-type-display-name (pg-column-type column))))

(defun analyze-indirect-insert-row (groups columns scope inputs coerce-input &optional raw-row)
  "Make one assignment per physical column, starting partial writes from SQL NULL."
  (loop for (attnum . entries) in groups
        for column = (aref columns (1- attnum))
        do (dolist (entry entries)
             (let ((field (getf (cddr entry) :field)))
               (when field
                 (reject-dml-field-assignment field column (when raw-row (aref raw-row (car entry)))))))
        collect
        (labels ((coerce-entry (slot destination partial-p)
                   (funcall coerce-input (aref inputs slot) destination slot partial-p)))
          (if (second (first entries))
              (analyze-subscript-assignments
               (loop for entry in entries for slot = (car entry)
                     collect (list* :input-slot slot :expr (when raw-row (aref raw-row slot))
                                    (cddr entry)))
               column scope (list :cast (list :const +null+) (pg-column-type column)
                                  (pg-column-typmod column))
               (lambda (item destination)
                 (coerce-entry (getf item :input-slot) destination t)))
              (coerce-entry (caar entries) column nil)))))

(defun analyze-indirect-insert-values (rows width groups columns scope)
  (let ((materialize-p (cdr rows)) (input-rows nil))
    (values
     (loop for row in rows
           collect
           (progn
             (unless (= (length row) width)
               (ereport "42601" "VALUES lists must all be the same length"))
             (let* ((raw (coerce row 'vector))
                    (inputs (map 'vector (lambda (form)
                                           (unless (eq (first form) :default)
                                             (analyze-common-type-input form scope t)))
                                 raw))
                    (input-row (when materialize-p (make-array width))))
               (when input-row (push input-row input-rows))
               (analyze-indirect-insert-row
                groups columns scope inputs
                (lambda (input column slot partial-p)
                  (let* ((form (aref raw slot))
                         (type (pg-column-type column))
                         (expression
                           (if (eq (first form) :default)
                               :default
                               (analyze-subquery-assignment
                                (or input (resolve-deferred-query-parameter form type scope))
                                column :subscript-p partial-p))))
                    (if input-row
                        (progn
                          (setf (aref input-row slot) (cons column expression))
                          (list :col (1+ slot) :type type :typmod (pg-column-typmod column)))
                        expression)))
                raw))))
     (nreverse input-rows))))

(defun analyze-indirect-insert (ast table columns scope)
  "Prepare scatter assignments for INSERT's explicit input columns."
  (let* ((column-targets (getf ast :column-targets))
         (width (length column-targets))
         (groups (group-insert-column-targets table column-targets))
         (attnums (mapcar #'car groups)))
    (flet ((check-width (count)
             (unless (= count width)
               (ereport "42601" "INSERT has mismatched target and expression counts"))))
      (if (getf ast :source)
          (let* ((source (prepare-select-internal
                          (list* :defer-set-output t (getf ast :source)) nil))
                 (outputs (coerce (getf source :targets) 'vector)))
            (check-width (length outputs))
            (values attnums nil source
                    (mapcar (lambda (expr) (list :expr expr))
                            (analyze-indirect-insert-row
                             groups columns scope outputs
                             (lambda (target column slot partial-p)
                               (analyze-insert-select-assignment
                                target column (1+ slot) scope (getf source :set-operation)
                                :subscript-p partial-p))))))
          (let ((rows (getf ast :rows)))
            (check-width (length (first rows)))
            (multiple-value-bind (assignments inputs)
                (analyze-indirect-insert-values rows width groups columns scope)
              (values attnums assignments nil nil inputs)))))))

(defun analyze-dml-update-assignments (items table scope qualifier &optional (scope-table table))
  "Group SET targets by column and retain source order within each group."
  (let* ((multi-query-p (some (lambda (item) (getf item :row-set-query)) items))
         (expanded (expand-dml-set-sources items scope))
         ;; Deparsing needs the original order when column grouping separates
         ;; array writes from other targets of the same subquery.
         (items (if multi-query-p
                    (loop for item in expanded for position from 0
                          collect (list* :set-position position item))
                    expanded))
         (groups nil)
         (inputs (analyze-update-inputs items scope)))
    (dolist (item items)
      (let* ((name (getf item :column))
             (group (assoc name groups :test #'equal))
             (field (getf item :field)))
        (when field
          (let ((column (or (find-column table name)
                            (ereport "42703" "column \"~a\" of relation \"~a\" does not exist"
                                     name (pg-class-name table)
                                     :hint (when (equal name qualifier)
                                             "SET target columns cannot be qualified with the relation name.")))))
            (reject-dml-field-assignment field column (getf item :expr))))
        (if group (push item (cdr group))
            (push (cons name (list item)) groups))))
    (loop for (name . reversed) in (nreverse groups)
          for column = (resolve-column-or-error table name)
          for assignments = (nreverse reversed)
          collect
          (cons column
                (cond ((every (lambda (item) (or (getf item :indices) (getf item :slice)))
                              assignments)
                       (analyze-subscript-update-assignments
                        assignments inputs
                        (aref (pg-class-columns scope-table) (1- (pg-column-attnum column)))
                        scope qualifier))
                      ((cdr assignments)
                       (ereport "42601" "multiple assignments to same column \"~a\"" name))
                      (t (coerce-update-input (first assignments) inputs scope column)))))))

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

(defun analyze-dml-subqueries (ast &key deparse-p)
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
                                        (prepare-on-conflict table (getf ast :on-conflict) (getf ast :alias) scope-table))))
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
                                 (getf (getf prepared :conflict) :inference-columns)
                                 (mapcar (lambda (item) (pg-column-attnum (car item))) (getf prepared :sets))
                                 (mapcar (lambda (item) (pg-column-attnum (car item)))
                                         (getf (getf prepared :conflict) :sets)))))
    ;; The joined DML source projects every input slot for execution. The
    ;; enclosing DML expressions identify the slots the SQL actually reads.
    (let ((source (getf prepared :dml-source))
          (predicate (getf (getf prepared :conflict) :arbiter-predicate)))
      (when (or source predicate)
        (setf prepared (copy-list prepared)))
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

(defun prepare-dml-subqueries (ast)
  (plan-dml-subqueries (analyze-dml-subqueries ast)))

(defvar *dml-bound-preparation* nil)

(defun statement-tracking-enabled-p (toplevel)
  "Check the current session's tracking mode for the statement's nesting level."
  (let ((mode (and *backend*
                   (gethash "pg_stat_statements.track" (backend-settings *backend*) "top"))))
    (or (equal mode "all") (and toplevel (equal mode "top")))))

(defun statement-tracking-store ()
  "Return the store and nesting classification for a new statement."
  (let ((store *statement-statistics-store*)
        (toplevel (not (or *statement-nested-p* *active-statement-observation*))))
    (values (when (and store (statement-tracking-enabled-p toplevel)) store)
            toplevel)))

(defun statement-track-planning-p ()
  (equal "on" (gethash "pg_stat_statements.track_planning" (backend-settings *backend*))))

(defun begin-planned-statement-observation (store toplevel queryid planning-ticks &optional text)
  "Attach a resolved workload identity and publish successful planning."
  (when queryid
    (when toplevel
      (sb-thread:with-mutex (*live-operation-lock*)
        (setf (backend-activity-queryid *backend*) queryid)))
    (when store
      (let* ((database (get-database (backend-database *backend*)))
             (user (backend-startup-user *backend*))
             (role (and user (authentication-committed-role user)))
             (userid (cond (role (pg-role-oid role))
                           ((equal user "postgres") +bootstrap-role-oid+))))
        (when (and database userid)
          (let ((key (list userid (database-oid database) toplevel queryid)))
            (when planning-ticks
              (store-statement-statistics-phase
               store key :planning (statement-observation-milliseconds planning-ticks) 0 text))
            (make-statement-observation :store store :key key :text text)))))))

(defun prepare-observed-dml (ast store toplevel)
  "Return the preparation, optional observation, and analyzed DML query ID."
  (unless (and *backend* *statement-statistics-store*)
    (return-from prepare-observed-dml (prepare-dml-subqueries ast)))
  (with-statement-planning ((analyzed (analyze-dml-subqueries ast))
                            (query-id (statement-dml-fingerprint (getf ast :type) analyzed))
                            ((prepared) (plan-dml-subqueries analyzed))
                            ticks (and store (statement-track-planning-p)))
    (values prepared
            (begin-planned-statement-observation
             store toplevel query-id ticks (getf ast :normalized-statement-text))
            query-id)))

(defun call-with-observed-dml (ast function)
  "Share one resolved plan between fingerprinting and ordinary DML execution."
  (declare (dynamic-extent function))
  (if (and *dml-bound-preparation* (eq ast (car *dml-bound-preparation*)))
      (funcall function)
      (with-dml-plan-retry
        (if (not (and *backend* *statement-statistics-store*))
            (let ((*dml-statement-observation* nil))
              (funcall function))
            (multiple-value-bind (store toplevel) (statement-tracking-store)
              (multiple-value-bind (prepared observation) (prepare-observed-dml ast store toplevel)
                (let ((*dml-bound-preparation* (cons ast prepared))
                      (*dml-statement-observation* observation))
                  (multiple-value-prog1
                      (call-with-statement-execution-slice observation function)
                    (finish-statement-observation observation :success)))))))))

(defvar *simple-dml-cache* nil
  "One literal mutation template per frontend loop, or NIL outside a connection.")

(defvar *simple-query-statement* nil
  "The parsed statement being dispatched, excluding nested DML by identity.")

(declaim (ftype function prepare-simple-dml))

(defun dml-execution-preparation (ast)
  (cond ((and *dml-bound-preparation* (eq ast (car *dml-bound-preparation*)))
         (cdr *dml-bound-preparation*))
        ((and *simple-dml-cache* (eq ast *simple-query-statement*)
              (member (getf ast :type) '(:update :delete))
              (not *statement-statistics-store*) (not *prepared-routine-bindings*)
              (not *query-plan-instrumentation-p*) (not (backend-catalog-transaction *backend*)))
         (prepare-simple-dml ast))
        (t (prepare-dml-subqueries ast))))

(defun revalidate-subquery-relations (relations)
  "Revalidate DML subquery reader relations and return RELATIONS."
  (revalidate-select-relations relations)
  relations)

(defun dml-foreign-key-readers (table prepared)
  "Resolve counterpart tables and indexes before joint relation admission."
  (let* ((type (getf prepared :dml-type))
         (merge-actions (when (eq type :merge) (mapcar (lambda (arm) (getf arm :action)) (getf prepared :arms))))
         (incoming (when (or (member type '(:update :delete))
                             (intersection merge-actions '(:update :delete))
                             (eq :update (getf (getf prepared :conflict) :action)))
                     (referencing-foreign-keys table)))
         (outgoing (when (case type
                           (:delete nil)
                           (:merge (intersection merge-actions '(:insert :update)))
                           (otherwise t))
                     (pg-class-foreign-keys table))))
    (with-write-lock
      (values (append (mapcar #'car incoming)
                      (mapcar (lambda (constraint)
                                (find-table-by-oid (pg-foreign-key-referenced-table-oid constraint)))
                              outgoing))
              (mapcar (lambda (constraint)
                        (find-index-by-oid (pg-foreign-key-referenced-index-oid constraint)))
                      (append outgoing (mapcar #'cdr incoming)))))))

(defun register-dml-subquery-relations (prepared &optional xid)
  ;; Admit the target write and every source read together. Registering the target
  ;; first can deadlock with an index builder waiting on that writer while blocking
  ;; a source reader. Admission excludes ordinary conflicting DDL. Concurrent
  ;; index readiness can change, so insertion rechecks the ready set under tree leases.
  ;; Check the portal's advertised shape before admission or any target write.
  (when *select-suppress-description*
    (check-result-column-shape
     (mapcar #'target->result-column (getf prepared :returning))
     *select-expected-result-columns*))
  (let* ((bound (getf prepared :bound-dml-sources))
         (table (if bound (bound-partition-table (getf prepared :table)) (getf prepared :table)))
         (relfilenode (pg-class-relfilenode table))
         (routing (prepare-partition-routing prepared table))
         (targets (when routing (partition-routing-targets routing)))
         (target-toast (pg-class-toast table))
         (target-toast-nodes (toast-storage-nodes target-toast))
         (relations (mapcar #'copy-list
                            (append (when (getf prepared :insert-source-plan)
                                      (getf (query-plan-prepared (getf prepared :insert-source-plan)) :relations))
                                    (when (getf prepared :dml-source-plan)
                                      (getf (query-plan-prepared (getf prepared :dml-source-plan)) :relations))
                                    (expression-subquery-relations prepared)
                                    (query-cte-relations prepared)
                                    (routine-partition-readers prepared))))
         (partitioned-p (or routing (some #'partition-scan-spec-p relations)))
         (xid (or xid (get-current-xid))))
    (when bound
      (dolist (spec relations)
        (when (partition-scan-spec-p spec)
          (setf (getf spec :table) (bound-partition-table (getf spec :table))))))
    (multiple-value-bind (counterparts indexes) (dml-foreign-key-readers table prepared)
      (register-relation-accesses
       (cons (table-admission-node table)
             (loop for target in targets collect (pg-class-relfilenode (partition-target-table target))))
       (append target-toast-nodes (partition-write-readers targets)
               (select-relation-reader-relfilenodes relations)
               (remove (table-admission-node table) (mapcan #'catalog-relation-storage-nodes counterparts) :test #'=)
               (mapcar #'pg-index-relfilenode indexes))
       xid (when partitioned-p *dml-partition-check*))
      (with-write-lock
        (dolist (counterpart counterparts) (ensure-current-table counterpart))
        (dolist (index indexes)
          (unless (eq index (find-index-by-oid (pg-index-oid index)))
            (ereport "40001" "referenced index changed during write admission")))
        ;; A direct write may have waited for ATTACH to install a new
        ;; constraint or for DETACH to remove one. Keep the granted scan
        ;; set for a parent, and refresh a direct target before projecting.
        (let ((current (admitted-partition-table table)))
          (unless routing (setf table current)))
        (validate-partition-targets targets)
        (unless (toast-storage-current-p table target-toast target-toast-nodes)
          (ereport "0A000" "TOAST storage changed during query planning"))
        (unless (eq (getf prepared :columns) (pg-class-columns table))
          (ereport "0A000" "table definition changed during query planning"))
        (refresh-on-conflict-arbiters table (getf prepared :conflict))
        (revalidate-subquery-relations relations)))
    (when (and target-toast-nodes (< (buf-nblocks (second target-toast-nodes)) 2))
      (ereport "XX001" "TOAST index is missing"))
    (values table relfilenode xid relations
            (append (when target-toast-nodes (list (second target-toast-nodes)))
                    (query-plan-index-relfilenodes
                     (%make-query-plan :physical '(:result)) relations))
            routing)))

(defvar *correlated-set-subplans* nil)

(defun execute-admitted-dml (prepared function table relfilenode xid relations domain)
  ;; Target scans and unique probes repeatedly check the same XIDs.
  ;; Keep the cache on the stack even for a single-row statement.
  (let* ((*dml-partition-check* nil)
         (*active-dml-target-oids* (cons (pg-class-oid table) *active-dml-target-oids*))
         (cache (when (and (null *clog-terminal-status-cache*)
                           (member (getf prepared :dml-type) '(:update :delete :merge)))
                  (make-clog-terminal-status-cache)))
         (*clog-terminal-status-cache* (or cache *clog-terminal-status-cache*))
         ;; Reuse the path while keeping WAL and file existence checks live.
         (*smgr-visibility-probe* (when relfilenode (make-smgr-visibility-probe relfilenode)))
         (*dml-column-defaults* (getf prepared :column-defaults))
         (*subquery-execution-active-p* t)
         (*subquery-result-cache* :deferred)
         (*subquery-registered-relations* relations)
         (*subquery-outer-frames* nil)
         (*correlated-set-subplans* (getf prepared :correlated-set-subplans))
         (*iterator-index-scan-domain-p* t)
         (*select-index-scans* *select-index-scans*))
    (declare (dynamic-extent cache))
    (call-with-query-cte-execution
     (null *query-execution-owner*)
     (lambda ()
       (call-with-select-index-lease-domain
        domain
        (lambda ()
          (detach-select-index-scans)
          (call-with-cte-definitions
           (getf prepared :ctes)
           (lambda ()
             (call-with-dml-returning-spool
              (getf prepared :returning)
              (lambda () (funcall function table relfilenode xid)))))))))))

(defun call-with-dml-subqueries (prepared function)
  (multiple-value-bind (table relfilenode xid relations domain *partition-routing*)
      (register-dml-subquery-relations prepared)
    (flet ((execute ()
             (execute-admitted-dml prepared function table relfilenode xid relations domain)))
      (if (and *dml-partition-check* (not (getf prepared :copy-from-p))
               (fresh-partition-snapshot-p relations *partition-routing*))
          (with-statement-snapshot (snap (lambda (token) (statement-start token nil)))
            (execute))
          (execute)))))

(defun call-with-dml-expression-evaluation (function)
  ;; Release enclosing leases before evaluation; child plans acquire their own
  ;; groups. Discharge remaining leases on exit before returning to mutation.
  (detach-select-index-scans)
  (unwind-protect (funcall function)
    (detach-select-index-scans)))

(defun coerce-dml-column-default (column)
  (cond ((and *dml-column-defaults* (gethash column *dml-column-defaults*))
         (eval-expr (gethash column *dml-column-defaults*) #()))
        ((pg-column-default-expression column) (insert-column-default column))
        (t (let ((value (insert-column-default column)))
             (if (eq value +null+) value
                 (eval-subquery-assignment
                  (analyze-subquery-assignment (list :const value :type :int8 :typmod -1) column) #()))))))

(defun subquery-update-values (table sets old &optional (environment old) inline-destination on-conflict-p)
  "Evaluate typed assignments against one old row, preserving compatible datum origins.
Assignment evaluation already coerces to the destination typmod and checks origin bytes.
INLINE-DESTINATION is a private row for origin-free inline batch assignments."
  (let* ((*multi-assignment-row-results* nil)
         (columns (pg-class-columns table))
         (new (if inline-destination (replace inline-destination old) (copy-seq old)))
         (compressed (unless inline-destination (make-array (length columns) :initial-element nil)))
         (descriptors (unless inline-destination (make-array (length columns) :initial-element nil))))
    ;; Correlated multi-output producers run in projection setup. Initplans
    ;; remain lazy so an uncorrelated source uses the statement cache.
    (dolist (subplan *correlated-set-subplans*)
      (push (cons subplan (eval-subquery-expression subplan environment))
            *multi-assignment-row-results*))
    (dolist (assignment sets)
      (let* ((column (car assignment))
             (expression (cdr assignment))
             (i (1- (pg-column-attnum column))))
        (multiple-value-bind (value origin descriptor)
            (if (eq expression :default)
                (values (coerce-dml-column-default column) nil nil)
                (eval-dml-assignment-with-origin expression environment column))
          (setf (aref new i) value)
          (unless inline-destination
            (setf (aref compressed i) origin
                  (aref descriptors i) descriptor)))))
    ;; ExecCrossPartitionUpdate does not look for a destination until
    ;; ExecDelete has claimed the row. A waiter may skip it or reproject
    ;; a different result, even if NEW falls in a gap.
    (let ((moving-p (and *partition-routing* (not on-conflict-p)
                         (partition-row-outside-bound-p table new))))
      (unless moving-p
        (when (or (null *partition-routing*) on-conflict-p)
          (check-partition-constraint table new on-conflict-p))
        (check-not-null new columns)
        (check-row-checks table new (pg-class-checks table)))
      (values new compressed descriptors moving-p))))

(defun datum-origin-assignment-compatible-p (source column)
  "Whether assignment coercion can pass SOURCE's datum without detoasting."
  (datum-origin-coercion-compatible-p
   (expr-type source) (expr-typmod source)
   (pg-column-type column) (pg-column-typmod column)))

(defun eval-dml-assignment-with-origin (expression environment column)
  "Evaluate once and return compatible compression and external descriptor bytes."
  (if (and (consp expression) (eq (first expression) :assignment))
      (let ((input (second expression)))
        (multiple-value-bind (raw origin)
            (eval-expr-with-origin input environment *query-row-origins*)
          (let* ((value (coerce-subquery-assignment-value expression raw))
                 (compatible
                   (and origin (datum-origin-assignment-compatible-p input column)
                        (equalp (aref (nth-value 2 (heap-tuple-layout (vector raw) (vector column))) 0)
                                (aref (nth-value 2 (heap-tuple-layout (vector value) (vector column))) 0)))))
            (values value
                    (and compatible
                         (or (not (datum-origin-external-p origin))
                             (not (char= (pg-column-effective-storage column) #\p)))
                         (datum-origin-compressed origin))
                    (and compatible (datum-origin-descriptor origin))
                    (and compatible origin)))))
      (values (eval-expr expression environment) nil nil)))

(defun complete-insert-target-p (attnums columns)
  (and (= (length attnums) (length columns))
       (loop for attnum in attnums for expected from 1 always (= attnum expected))))

(defun inline-source-target-p (prepared attnums columns)
  "INSERT SELECT may omit plain columns which become SQL NULL. Leave
defaults, including sequence calls, on the ordinary row path. Explicitly
reordered targets also need PROJECT-INSERT-ROW's attribute mapping."
  (and (getf prepared :insert-source-plan)
       (= (length (getf prepared :source-assignments)) (length attnums))
       (loop for column across columns
             always (and (not (pg-column-dropped-p column))
                         (or (member (pg-column-attnum column) attnums)
                             (not (or (pg-column-default-expression column)
                                      (pg-column-default-sequence-name column))))))))

(defun inline-heap-insert-target-p (prepared table xid &optional allow-indexes-p)
  "Check batch eligibility before evaluating any inputs. The second value
is a heap's index set. For a parent, the third value maps each admitted
destination to its own ready indexes. Publication checks readiness again."
  (let ((attnums (getf prepared :attnums)))
    (when (and (not (or (getf prepared :conflict) (getf prepared :returning)
                        (getf prepared :ctes) (pg-class-checks table)
                        (pg-class-partition-bound table)
                        (logical-capture-xid-needed-p xid)))
               (or (complete-insert-target-p attnums (pg-class-columns table))
                   (inline-source-target-p prepared attnums (pg-class-columns table))))
      (flet ((ready (heap)
               (ensure-current-table heap)
               (let ((indexes (table-indexes heap nil #'pg-index-ready-p)))
                 (unless (or (null indexes)
                             (and allow-indexes-p (every #'literal-insert-batch-index-p indexes)))
                   (return-from inline-heap-insert-target-p nil))
                 indexes)))
        (with-catalog-read-lock
          (if (pg-class-partitioning table)
              (let ((by-target (make-hash-table :test #'eq)))
                (unless (and *partition-routing* (eq table (partition-routing-parent *partition-routing*)))
                  (return-from inline-heap-insert-target-p nil))
                (dolist (target (partition-routing-targets *partition-routing*))
                  (let ((heap (partition-target-table target)))
                    (when (or (partition-leaf-slots heap) (pg-class-checks heap) (pg-class-foreign-keys heap))
                      (return-from inline-heap-insert-target-p nil))
                    (setf (gethash target by-target) (ready heap))))
                (values t nil by-target))
              (values t (ready table))))))))

(defun literal-heap-insert-p (prepared table xid &optional allow-indexes-p)
  "Batch only literal assignments whose row preparation has no SQL side effects."
  (let ((rows (getf prepared :rows))
        (width (length (pg-class-columns table))))
    (and (rest rows)
         (null (getf prepared :insert-source-plan))
         (null (getf prepared :indirect-input-rows))
         (every (lambda (row)
                  (and (= (length row) width)
                       (every (lambda (expression)
                                (and (consp expression)
                                     (case (first expression)
                                       (:const t)
                                       (:assignment (immutable-literal-expression-p (second expression))))))
                              row)))
                rows)
         (inline-heap-insert-target-p prepared table xid allow-indexes-p))))

(defun inline-insert-values-p (values &optional inline-writer-p)
  "The bounded writer checks the packed size of JSONB and numeric values."
  (every (lambda (value)
           (typecase value
             (sql-array
              ;; Bound speculative encoding by the largest physical element.
              ;; INET fits in 24 bytes including the varlena header and alignment.
              (let* ((type (sql-array-element-type-id value))
                     (width (if (eq type :inet) 24 (sql-array-fixed-element-width type))))
                (and width (<= (* width (length (sql-array-elements value)))
                               +toast-tuple-target+))))
             (sql-jsonb inline-writer-p)
             (vector (<= (length value) +toast-tuple-target+))
             (t (not (or (heap-external-varlena-p value)
                         (heap-compressed-varlena-p value))))))
         values))

(defun make-bounded-inline-writer (columns xid cid layout scratch slots)
  "Bound encoding before tuple formation, even for nested JSONB and
large numeric coefficients. Reuse an immutable value's bytes until the
input changes. A declined row takes the ordinary TOAST path."
  (let* ((width (length columns))
         (previous (make-array width :initial-element nil))
         (payloads (make-array width :initial-element nil)))
    (lambda (values destination)
      (block encode
        (dolist (i slots)
          (let ((value (aref values i)))
            (unless (eq value (svref previous i))
              (let ((bytes (unless (eq value +null+)
                             (or (ecase (pg-column-type (aref columns i))
                                   (:jsonb (sql-jsonb-to-octets value +toast-tuple-target+))
                                   (:numeric (sql-numeric-to-varlena-payload value +toast-tuple-target+)))
                                 (return-from encode nil)))))
                (setf (svref payloads i) bytes
                      (svref previous i) value)))))
        (form-heap-tuple values columns xid 0 cid 0 0 (null layout) layout destination scratch payloads)))))

(defun make-inline-insert-writer (columns xid cid layout)
  "Share the heap batch writer across VALUES, INSERT SELECT and UPDATE.
With no layout scratch, foreign key probes need private varlena payloads
after publication. The batch writer only returns tuple bytes."
  (let ((bounded (loop for column across columns for i from 0
                       when (member (pg-column-type column) '(:jsonb :numeric)) collect i))
        (scratch (when (and layout (some (lambda (column)
                                           (member (pg-column-type column) '(:text :varchar)))
                                         columns))
                   (make-array (length columns) :initial-element nil))))
    (cond (bounded (make-bounded-inline-writer columns xid cid layout scratch bounded))
          (layout (make-heap-batch-writer columns xid cid layout scratch))
          (t (lambda (values destination)
               (form-heap-tuple values columns xid 0 cid 0 0 t nil destination))))))

(defun prepare-literal-heap-insert (expressions columns write-row &optional values-buffer destination)
  "Prepare one inline row without publishing it.
With VALUES-BUFFER, return only the owned tuple octets and reuse the buffer
on the next call. Otherwise return the values, tuple, and varlena as a list.
Return NIL for a scalar retry if coercion, row checks, or the size limit fail."
  (handler-case
      (let* ((evaluate (lambda (expression)
                         (if (eq (first expression) :const)
                             (second expression)
                             (eval-subquery-assignment expression nil))))
             (values (if values-buffer
                         (map-into values-buffer evaluate expressions)
                         (map 'vector evaluate expressions))))
        (check-not-null values columns)
        (when (inline-insert-values-p values t)
          (multiple-value-bind (tuple varlena)
              (funcall write-row values destination)
            (when (and tuple (<= (length tuple) +toast-tuple-target+))
              (if values-buffer tuple (list values tuple varlena))))))
    (pg-error (condition)
      ;; Interrupt delivery may already have consumed the pending request.
      (unless (literal-insert-replayable-error-p condition)
        (error condition))
      nil)))

(defun publish-inline-heap-insert-batch (table relfilenode xid tuples &key (return-tids-p t) compaction-scratch-cell)
  "Publish TUPLES while the target remains current and has no ready indexes."
  (when (insert-indexes-current-p table nil)
    (heapam-insert-formed-tuples relfilenode tuples xid :return-tids-p return-tids-p
                                                        :compaction-scratch-cell compaction-scratch-cell)))

(defun insert-literal-heap-batches (table relfilenode xid columns rows scalar record-reference indexes)
  "Write bounded literal batches, using SCALAR for any chunk that cannot batch.
Return only the count published here. SCALAR counts its own insertions.
Only foreign key checks need TIDs and encoded payloads after publication.
After an indexed chunk falls back, leave the rest of the statement to SCALAR."
  (let* ((cid (backend-command-id *backend*))
         (width (length columns))
         (*btree-posting-scratch-cell*
           (when indexes (list nil)))
         (keep-values-p (or record-reference indexes))
         (values-buffer (unless keep-values-p (make-array width)))
         (branch-scratches (loop repeat (length indexes) collect (make-buf-spill-read-cache :spill-only-p t)))
         (layout-scratch (unless record-reference
                           (cons (make-array width) (make-array width))))
         (write-row (make-inline-insert-writer columns xid cid layout-scratch))
         (ordinary-size 64)
         (buffers (make-array ordinary-size :initial-element nil))
         (compaction (unless indexes (list nil)))
         (published 0))
    (loop while rows
          for chunk = rows
          for prepared = (progn
                           (check-for-interrupts)
                           (loop for i below (length buffers) while rows
                                 for row = (prepare-literal-heap-insert
                                            (pop rows) columns write-row values-buffer (svref buffers i))
                                 unless row do (return nil)
                                   do (setf (svref buffers i) (if keep-values-p (second row) row))
                                 collect row))
          for result = (when prepared
                         (if indexes
                             (multiple-value-bind (tids groupable)
                                 (publish-indexed-insert-batch
                                  table relfilenode xid indexes prepared
                                  :branch-scratches branch-scratches :inline-toast-p t
                                  :group-leaves-p (> (length buffers) ordinary-size))
                               ;; Widen only after individual probes. Increasing
                               ;; keys already share the rightmost append path.
                               (when (and groupable (= (length buffers) ordinary-size)
                                          (nthcdr ordinary-size rows))
                                 (setf buffers (adjust-array buffers (loop for tail on rows repeat 1024 count tail)
                                                             :initial-element nil)))
                               tids)
                             (publish-inline-heap-insert-batch
                              table relfilenode xid
                              (if record-reference (mapcar #'second prepared) prepared)
                              :return-tids-p (not (null record-reference))
                              :compaction-scratch-cell compaction)))
          do (if result
                 (progn
                   (when record-reference
                     (loop for row in prepared for (block . offnum) in result
                           do (funcall record-reference (first row) (third row) block offnum cid)))
                   (incf published (length prepared)))
                 (progn
                   (when layout-scratch (fill (cdr layout-scratch) nil))
                   ;; An unsuccessful preparation consumed the failing row too.
                   (when indexes (setf rows nil))
                   (loop until (eq chunk rows) do (funcall scalar (pop chunk) nil)))))
    published))

(defun map-insert-values-rows (prepared insert-row)
  "Evaluate multirow indirect inputs before applying bounds or grouping by attribute."
  (let ((rows (getf prepared :rows)))
    (if (getf prepared :indirect-input-rows)
        (loop for row in rows for inputs in (getf prepared :indirect-input-rows)
              do (check-for-interrupts)
                 (funcall insert-row row
                          (call-with-dml-expression-evaluation
                           (lambda ()
                             (map 'vector (lambda (cell)
                                            (if (eq (cdr cell) :default)
                                                (coerce-dml-column-default (car cell))
                                                (eval-expr (cdr cell) nil)))
                                  inputs)))))
        (dolist (row rows) (funcall insert-row row nil)))))

(defun map-insert-select-rows (source prepared relfilenode insert-row &key (capture-origins-p t))
  "Stream the SELECT projection under its snapshot into the target relation.
Generated inputs and fixed-width projections need no compressed datum origins."
  (let* ((relations (subquery-registered-relations source))
         (expressions (mapcar (lambda (target) (getf target :expr))
                              (getf prepared :source-assignments)))
         (physical (query-plan-physical source))
         (borrow-row-values-p (and (not capture-origins-p) (project-set-projection-node physical)))
         (*datum-origin-capture*
           (and capture-origins-p (simple-datum-origin-plan-p physical relations)))
         (*query-row-origins* nil)
         (*btree-equality-probe-pages* (make-btree-equality-probe-workspace))
         (*wal-insert-spill-buffer* (when relfilenode (make-wal-insert-spill-buffer :relfilenode relfilenode))))
    (map-query-plan-rows source relations
                         (if borrow-row-values-p
                             (lambda (row) (funcall insert-row expressions row))
                             (lambda (row) (funcall insert-row expressions (car row))))
                         :borrow-row-values-p borrow-row-values-p)))

(defun inline-insert-scalar-type-p (type)
  (member type '(:int2 :int4 :int8 :float4 :float8 :date :time :timestamp :timestamptz :interval)))

(defun inline-insert-scalar-p (expr)
  "Recognize built-in arithmetic over fixed-width inputs. None of these
expressions can observe delayed writes. Indexed batches replay pending
rows before reporting a later arithmetic error."
  (and (inline-insert-scalar-type-p (expr-type expr))
       (case (first expr)
         ((:col :const :parameter) t)
         (:cast (inline-insert-scalar-p (second expr)))
         (:binop (and (member (second expr) '("+" "-" "*" "/" "%") :test #'equal)
                      (inline-insert-scalar-p (third expr))
                      (inline-insert-scalar-p (fourth expr)))))))

(defun inline-text-concat-p (expression operand-p)
  "Recognize native text concatenation with operands that may run before
earlier writes. The INSERT and UPDATE paths have different input proofs."
  (and (eq (first expression) :concat)
       (eq (expr-type expression) :text)
       (eq (expr-type (second expression)) :text)
       (eq (expr-type (third expression)) :text)
       (funcall operand-p (second expression))
       (funcall operand-p (third expression))))

(defun inline-insert-select-plan-p (node)
  "Recognize generated input whose evaluation cannot observe delayed heap writes.
Text concatenation and integer-to-text conversion use built-in evaluation and
can batch with generated rows without invoking a routine or reading a table."
  (labels ((value-p (expression)
             (case (first expression)
               ((:col :const :parameter) t)
               (:binop (inline-insert-scalar-p expression))
               (:func (bind-jsonb-constructor expression))
               (:case
                   (and (every (lambda (clause)
                                 (and (batch-integer-qualification-p (first clause))
                                      (value-p (second clause))))
                               (second expression))
                        (or (null (third expression)) (value-p (third expression)))))
               (:concat (inline-text-concat-p expression #'value-p))
               (:cast
                (and (member (expr-type expression) '(:int2 :int4 :int8 :text))
                     (member (expr-type (second expression)) '(:int2 :int4 :int8))
                     (value-p (second expression))))))
           (series-p (call)
             (and (eq (first call) :set-func)
                  (equal (second call) "generate_series")
                  (let ((types (getf (cdddr call) :builtin-argument-types)))
                    (and types (every (lambda (type) (member type '(:int4 :int8))) types)))
                  (every #'value-p (third call)))))
    (case (first node)
      (:result (null (rest node)))
      (:project (and (every (lambda (target) (value-p (getf target :expr))) (second node))
                     (inline-insert-select-plan-p (third node))))
      (:project-set (and (every #'series-p (second node))
                         (inline-insert-select-plan-p (third node))))
      (:subquery-scan (and (eql (third node) 0)
                           (inline-insert-select-plan-p (fourth node)))))))

(defun inline-batch-column-p (column)
  "Admit only values whose speculative encoding is bounded by the inline writer."
  (let ((type (pg-column-type column)))
    (or (not (heap-varlena-type-p type))
        (member type '(:bytea :text :varchar :bpchar :jsonb :numeric)))))

(defun inline-heap-insert-select-source-p (source table)
  "Permit delayed heap publication for a distinct, read-only scan.
Only simple projections and built-in arithmetic over fixed-width scalars
can run between writes. Capture varlena origins for scalar fallback."
  (let* ((plan (query-plan-physical source))
         (scan (and (eq (first plan) :project) (third plan))))
    (and (eq (first scan) :seq-scan) (not (fourth plan))
         (every (lambda (column)
                  (let ((type (pg-column-type column)))
                    (or (inline-insert-scalar-type-p type) (member type '(:bytea :text :varchar :bpchar)))))
                (pg-class-columns table))
         (every (lambda (target)
                  (let ((expr (getf target :expr)))
                    (or (inline-insert-scalar-p expr)
                        (and (member (first expr) '(:col :const :parameter))
                             (member (expr-type expr) '(:bytea :text :varchar :bpchar))))))
                (second plan))
         (let ((relation (physical-scan-relation scan (subquery-registered-relations source))))
           (and (not (or (getf relation :virtual-p) (getf relation :row-source)))
                (let* ((from (getf relation :table))
                       (bound (pg-class-partition-bound from)))
                  (and (/= (pg-class-oid from) (pg-class-oid table))
                       (not (and bound (eql (partition-bound-parent-oid bound) (pg-class-oid table)))))))))))

(defun inline-insert-select-p (source prepared table xid)
  "Batch independent sources with a known assignment for each supplied column."
  (let ((columns (pg-class-columns table))
        (assignments (getf prepared :source-assignments)))
    (and (= (length (getf prepared :attnums)) (length assignments))
         (every #'inline-batch-column-p columns)
         (every (lambda (target)
                  (let ((assignment (getf target :expr)))
                    (and (consp assignment) (eq (first assignment) :assignment)
                         (consp (second assignment))
                         (member (first (second assignment)) '(:col :const :parameter)))))
                assignments)
         (let ((generated (inline-insert-select-plan-p (query-plan-physical source))))
           (and (or generated (inline-heap-insert-select-source-p source table))
                (inline-heap-insert-target-p prepared table xid (or generated (pg-class-partitioning table))))))))

(defun batch-replayable-row-error-p (condition)
  "Recognize the data and NOT NULL errors a speculative row can raise.
The admitted projection has no SQL side effects. Cancellation
and internal failures propagate immediately."
  (and (literal-insert-replayable-error-p condition)
       (let ((state (pg-error-sqlstate condition)))
         (or (string= state "23502") (string= state "23514")
             (and (>= (length state) 2)
                  (string= state "22" :end1 2))))))

(defun call-with-inline-insert-batches (table relfilenode xid indexes by-target produce &key bulk-p)
  "Publish bounded batches of input rows already coerced to target types.
PRODUCE calls its argument with each row and optional compressed values.
Flush before changing the target so errors and index probes follow input order.
Replay rejected batches in input order. A later source error must allow the
pending prefix to report an earlier scalar error. The publisher copies tuple
bytes before releasing the batch, so tuple buffers can be reused. Pending
indexed rows are (values tuple) publisher entries. Unindexed batches retain
value vectors for replay and tuples in a separate list. BULK-P admits larger
page groups for unindexed COPY, which has no delayed index errors."
  (let* ((columns (pg-class-columns table))
         (target nil)
         (branch-scratch (and (or indexes by-target) (make-buf-spill-read-cache)))
         (cid (backend-command-id *backend*))
         (width (length columns))
         (layout (cons (make-array width) (make-array width)))
         (write-row (make-inline-insert-writer columns xid cid layout))
         ;; Narrow unindexed rows can pack several hundred to a page.
         ;; Bound retained values and tuple bytes as well as row count.
         (batch-size (if bulk-p 512 64))
         (batch-bytes 0)
         (compaction-scratch-cell (unless indexes (list nil)))
         (tuple-buffers (make-array batch-size :initial-element nil))
         (unindexed-tuples nil)
         (pending-rows nil)
         (pending 0)
         (batching-p t)
         (count 0))
    (labels ((record (n)
               (incf count n)
               (when target (incf (partition-target-inserted target) n)))
             (insert-scalar (values &optional compressed)
               (insert-tuple-with-unique table values :compressed-reuse compressed)
               (record 1))
             (replay-rows (batch-rows)
               (dolist (entry batch-rows)
                 (insert-scalar (if indexes (first entry) entry))))
             (flush ()
               (when pending-rows
                 (check-for-interrupts)
                 (let ((publish-tuples (nreverse unindexed-tuples))
                       (publish-rows (nreverse pending-rows))
                       (size pending))
                   ;; A publisher error may follow writes. Only unpublished input can replay.
                   (setf unindexed-tuples nil pending-rows nil pending 0 batch-bytes 0)
                   (if (if indexes
                           (publish-indexed-insert-batch
                            table relfilenode xid indexes publish-rows
                            :branch-scratch branch-scratch :inline-toast-p t)
                           (progn
                             (detach-select-index-scans)
                             (publish-inline-heap-insert-batch
                              table relfilenode xid publish-tuples :return-tids-p nil
                              :compaction-scratch-cell compaction-scratch-cell)))
                       (record size)
                       (progn
                         (setf batching-p nil)
                         (replay-rows publish-rows))))))
             (append-row (values &optional compressed)
               (when by-target
                 (let ((next (route-partition-row *partition-routing* values)))
                   (unless (eq target next)
                     (flush)
                     (setf target next table (partition-target-table next)
                           relfilenode (pg-class-relfilenode table)
                           indexes (gethash target by-target)))))
               (check-not-null values (pg-class-columns table))
               (let ((tuple
                       (when (and batching-p (null compressed)
                                  (inline-insert-values-p values t))
                         (flet ((form-tuple ()
                                  (funcall write-row values (svref tuple-buffers pending))))
                           (if indexes
                               (handler-case (form-tuple)
                                 (pg-error (condition)
                                   (unless (batch-replayable-row-error-p condition)
                                     (error condition))
                                   (fill (cdr layout) nil)
                                   nil))
                               (form-tuple))))))
                 (if (and tuple (<= (length tuple) +toast-tuple-target+))
                     (progn
                       (setf (svref tuple-buffers pending) tuple)
                       (if indexes
                           (push (list values tuple) pending-rows)
                           (progn
                             (push values pending-rows)
                             (push tuple unindexed-tuples)))
                       (when (or (= (incf pending) batch-size)
                                 (and bulk-p
                                      (>= (incf batch-bytes (+ (length tuple) (* width 8))) 65536)))
                         (flush)))
                     (progn
                       (when tuple (fill (cdr layout) nil))
                       (flush)
                       (insert-scalar values compressed))))))
      (declare (dynamic-extent #'append-row))
      (if (or indexes by-target)
          (handler-case (funcall produce #'append-row)
            (pg-error (condition)
              (when (and pending-rows (batch-replayable-row-error-p condition))
                (replay-rows (nreverse pending-rows)))
              (error condition)))
          (funcall produce #'append-row))
      (flush))
    count))

(defun insert-inline-row-batches (source prepared table relfilenode xid &optional indexes by-target)
  "Project a SELECT or VALUES input, preserving origins for scalar retry."
  (let* ((columns (pg-class-columns table))
         (direct (and source (complete-insert-target-p (getf prepared :attnums) columns)))
         (readers nil)
         (capture (and source (some (lambda (c) (heap-varlena-type-p (pg-column-type c))) columns)
                       (not (inline-insert-select-plan-p (query-plan-physical source))))))
    (call-with-inline-insert-batches
     table relfilenode xid indexes by-target
     (lambda (emit)
       (flet ((project (expressions environment)
                (check-for-interrupts)
                (multiple-value-bind (values compressed)
                    (if (or (not direct) (and capture (some #'identity *query-row-origins*)))
                        (project-insert-row prepared columns expressions environment nil)
                        (progn
                          (unless readers (setf readers (mapcar #'bind-row-assignment expressions)))
                          (map 'vector (lambda (reader) (funcall reader environment)) readers)))
                  (funcall emit values compressed))))
         (if source
             (map-insert-select-rows source prepared relfilenode #'project :capture-origins-p capture)
             (map-insert-values-rows prepared #'project)))))))

(defun insert-dml-row (table values compressed &optional command-id)
  "Insert a checked row and record its logical change using the selected publications."
  (multiple-value-bind (block off publications)
      (insert-tuple-with-unique table values :publication-kind :insert :compressed-reuse compressed
                                             :command-id command-id)
    (logical-note-row-change :insert table :new-values values :publication-selection publications)
    (values block off)))

(defun merge-insert-row (arm table environment command-id)
  "Evaluate a prepared INSERT arm and return its row values and TID."
  (let* ((columns (pg-class-columns table))
         (values (make-array (length columns) :initial-element +null+))
         (compression nil)
         (attnums (getf arm :attnums))
         (expressions (getf arm :values)))
    (call-with-dml-expression-evaluation
     (lambda ()
       (loop for column across columns for slot from 0
             for input = (position (pg-column-attnum column) attnums)
             for expression = (and input (nth input expressions))
             do (setf (aref values slot)
                      (if (or (null input) (eq expression :default))
                          (coerce-dml-column-default column)
                          (multiple-value-bind (value compressed)
                              (eval-dml-assignment-with-origin expression environment column)
                            (when compressed
                              (unless compression
                                (setf compression (make-array (length columns) :initial-element nil)))
                              (setf (aref compression slot) compressed))
                            value))))))
    (check-not-null values columns)
    (check-table-constraints table values)
    (detach-select-index-scans)
    (multiple-value-bind (block off) (insert-dml-row table values compression command-id)
      (values values block off))))

(defun project-insert-row (prepared columns expressions environment collect-conflict-origins)
  "Evaluate the input once using the logical target's assignments and defaults."
  (let ((compressed nil) (datum-origins nil))
    (flet ((eval-assignment (expression column)
             (multiple-value-bind (value compression descriptor datum-origin)
                 (eval-dml-assignment-with-origin expression environment column)
               (declare (ignore descriptor))
               (when compression
                 (unless compressed (setf compressed (make-array (length columns) :initial-element nil)))
                 (setf (aref compressed (1- (pg-column-attnum column))) compression))
               (when (and collect-conflict-origins datum-origin)
                 (unless datum-origins
                   (setf datum-origins (make-array (length columns) :initial-element nil)))
                 (setf (aref datum-origins (1- (pg-column-attnum column))) datum-origin))
               value)))
      (let ((values (make-array (length columns) :initial-element +null+))
            ;; Multi-row VALUES evaluates supplied expressions in source order
            ;; before omitted defaults in physical attribute order.
            (source-values
              (when (and (cdr (getf prepared :rows))
                         (null (getf prepared :indirect-input-rows)))
                (coerce
                 (loop for expression in expressions
                       for attnum in (getf prepared :attnums)
                       collect (if (eq expression :default)
                                   (coerce-dml-column-default
                                    (aref columns (1- attnum)))
                                   (eval-assignment expression (aref columns (1- attnum)))))
                 'vector))))
        (loop for column across columns for attnum from 1
              for source-position = (position attnum (getf prepared :attnums))
              for expression = (when source-position
                                 (nth source-position expressions))
              do (setf (aref values (1- attnum))
                       (cond ((and source-values source-position)
                              (aref source-values source-position))
                             ((or (null source-position) (eq expression :default))
                              (coerce-dml-column-default column))
                             (t (eval-assignment expression column)))))
        (values values compressed datum-origins)))))

(defun exec-insert-subqueries-body (stream ast)
  (let ((*datum-origin-capture* nil)
        (*query-row-origins* nil)
        (prepared (dml-execution-preparation ast)))
    (call-with-dml-subqueries
     prepared
     (lambda (table rel xid)
       (let* ((cid (backend-command-id *backend*))
              (columns (getf prepared :columns))
              (count 0)
              (updated 0)
              (returning (getf prepared :returning))
              (key-references nil)
              (child-probes (prepare-child-foreign-key-probes table))
              (key-changes nil)
              (collect-conflict-origins (eq :update (getf (getf prepared :conflict) :action)))
              (parent-references (when collect-conflict-origins (referencing-foreign-keys table))))
         (send-dml-returning-description stream returning)
         (labels
             ((insert-row (expressions environment)
                (check-for-interrupts)
                (multiple-value-bind (values compressed origins)
                    (call-with-dml-expression-evaluation
                     (lambda () (project-insert-row prepared columns expressions environment collect-conflict-origins)))
                  (multiple-value-bind (destination target values compressed)
                      (checked-insert-target table values compressed)
                    (multiple-value-bind (action actual old parent-changes block off old-own-p)
                        (if (getf prepared :conflict)
                            (insert-tuple-on-conflict destination values (getf prepared :conflict) target cid
                                                      :compressed-reuse compressed :datum-origins origins
                                                      :parent-references parent-references)
                            (multiple-value-bind (block off) (insert-dml-row destination values compressed cid)
                              (values :insert values nil nil block off)))
                      (unless (eq action :nothing)
                        (cond ((null target) (when (eq action :update) (incf updated)))
                              ((eq action :update) (incf (partition-target-updated target)))
                              (t (incf (partition-target-inserted target))))
                        (setf key-changes (nreconc parent-changes key-changes))
                        (when child-probes
                          (setf key-references
                                (nconc (lock-foreign-key-child-references
                                        table child-probes actual (list block off cid)
                                        old old-own-p)
                                       key-references)))
                        (incf count)
                        (emit-dml-returning stream returning actual :old-values old :new-values actual
                                                                    :row-identities (getf prepared :returning-identities)
                                                                    :partition-slots (and target (partition-target-slots target))
                                                                    :old-table destination :new-table destination)))))))
           ;; Stream the independent SELECT projection under the original snapshot,
           ;; including when source and target are the same relation.
           (let ((source (getf prepared :insert-source-plan)))
             (if source
                 (multiple-value-bind (batchable-p indexes by-target)
                     (and (null child-probes) (inline-insert-select-p source prepared table xid))
                   (if batchable-p
                       (incf count (insert-inline-row-batches source prepared table rel xid indexes by-target))
                       (map-insert-select-rows source prepared rel #'insert-row)))
                 (let ((*datum-origin-capture* t)
                       ;; Multirow VALUES may fall back to individual uniqueness
                       ;; checks. Reuse private buffers across rows, as for SELECT.
                       (*btree-equality-probe-pages*
                         (when (rest (getf prepared :rows)) (make-btree-equality-probe-workspace))))
                   (multiple-value-bind (batchable-p indexes by-target)
                       (literal-heap-insert-p prepared table xid (null child-probes))
                     (cond
                       (by-target (incf count (insert-inline-row-batches nil prepared table rel xid nil by-target)))
                       (batchable-p
                        (let* ((record-reference
                                 (when child-probes
                                   (lambda (values varlena block offnum cid)
                                     (setf key-references
                                           (nconc (lock-foreign-key-child-references
                                                   table child-probes values (list block offnum cid) nil nil varlena)
                                                  key-references)))))
                               (published (insert-literal-heap-batches
                                           table rel xid columns (getf prepared :rows) #'insert-row
                                           record-reference indexes)))
                          (incf count published)))
                       (t (map-insert-values-rows prepared #'insert-row))))))))
         (check-foreign-key-child-references table key-references)
         (check-foreign-key-parent-changes table (nreverse key-changes) t)
         (if *partition-routing*
             (note-partition-changes *partition-routing*)
             (note-maintenance-changes rel (- count updated) updated 0))
         (finish-dml-command stream returning (format nil "INSERT 0 ~a" count) count))))))

(defun exec-insert-subqueries (stream ast)
  (call-with-maintenance-statement (lambda () (exec-insert-subqueries-body stream ast))))

(defun delete-cascade-candidates (prepared table relfilenode xid scalar)
  "Delete leaf cascade rows in bounded page batches, rechecking conflicts with SCALAR."
  (let ((block nil)
        (candidates nil)
        (size 0)
        (deleted 0)
        (cid (backend-command-id *backend*))
        (qualification (let ((where (getf prepared :where)))
                         (or (prepared-row-qualification where)
                             (lambda (values) (eval-expr where values))))))
    (flet ((flush ()
             (when candidates
               (check-for-interrupts)
               (setf candidates (nreverse candidates))
               (if (heapam-delete-page-candidates relfilenode block candidates xid cid)
                   (incf deleted size)
                   (dolist (candidate candidates)
                     (funcall scalar candidate #() nil nil)))
               (setf candidates nil size 0))))
      (heapam-scan
       relfilenode (pg-class-columns table) *current-snapshot*
       (lambda (candidate)
         (let ((candidate-block (htup-block candidate)))
           (when (or (= size 64) (not (eql block candidate-block)))
             (flush))
           (setf block candidate-block)
           (incf size)
           (push candidate candidates))
         nil)
       :raw-filter (prepared-single-column-heap-filter table (getf prepared :where))
       :values-filter
       (lambda (values)
         (check-for-interrupts)
         (true-p (funcall qualification values))))
      (flush))
    deleted))

(defun check-foreign-key-action-snapshot (tuple crosscheck)
  "Require the actual target version to be visible to the transaction snapshot."
  (when (and crosscheck (not (htup-visible-p tuple crosscheck)))
    (ereport "40001" "could not serialize access due to concurrent update")))

(defun simple-delete-toast-demand (prepared table where)
  "Keep external columns outside a simple DELETE predicate as physical pointers."
  (unless (or (getf prepared :dml-source) (getf prepared :dml-source-plan)
              (getf prepared :ctes) (getf prepared :sublinks)
              (getf prepared :dml-one-time-quals) (getf prepared :returning)
              (not (pg-class-toast table)))
    (let ((slots nil)
          (width (length (pg-class-columns table))))
      (when (or (null where)
                (walk-toast-demand-expression
                 where (lambda (slot)
                         (when (and (integerp slot) (<= 1 slot width))
                           (pushnew slot slots)
                           t))
                 :update))
        (when (< (length slots) width) (cons table slots))))))

(defun batch-integer-qualification-p (where)
  "Recognize qualifications that can be evaluated ahead of earlier row writes.
A later qualification must never raise an error ahead of an earlier row conflict.
On success also return its last required zero-based column, or -1 for none."
  (let ((last-slot -1))
    (labels ((integer-width (form)
               (case (expr-type form) (:int2 16) (:int4 32) (:int8 64)))
             (literal-integer (form)
               (let ((width (integer-width form)))
                 (when width
                   (case (first form)
                     (:const (and (integerp (second form)) (second form)))
                     (:cast
                      (let ((value (literal-integer (second form))))
                        (when (and value (< (integer-length value) width))
                          value)))))))
             (integer-operand-p (form)
               (let ((width (integer-width form)))
                 (when width
                   (case (first form)
                     (:col (setf last-slot (max last-slot (1- (second form)))))
                     (:const (literal-integer form))
                     (:cast
                      (let ((operand (second form)))
                        (or (literal-integer form)
                            (and (integer-operand-p operand)
                                 (<= (integer-width operand) width)))))
                     (:binop
                      (and (equal (second form) "%")
                           (integer-operand-p (third form))
                           (let ((divisor (literal-integer (fourth form))))
                             (and divisor (plusp divisor)))))))))
             (predicate-p (form)
               (case (first form)
                 ((:bool :const)
                  (and (eq (expr-type form) :bool)
                       (member (second form) (list t nil +null+))))
                 ((:and :or)
                  (and (predicate-p (second form)) (predicate-p (third form))))
                 (:not (predicate-p (second form)))
                 (:binop
                  (and (member (second form) '("=" "<>" "<" "<=" ">" ">=") :test #'equal)
                       (integer-operand-p (third form)) (integer-operand-p (fourth form)))))))
      (values (or (null where) (predicate-p where)) last-slot))))
(defconstant +dml-page-batch-size+ 64)
(defun map-dml-page-batches (prepared table scalar publish toast-demand &key decode-through delete-tids-p inline-only-p (page-limit 1))
  "Offer distinct TIDs from one target scan without a joined source.
Replay a rejected group in its original expression environment. Return only
the number published in batches. INLINE-ONLY-P keeps expanded TOAST values
out of the pending group and preserves their origins through scalar execution.
DELETE-TIDS-P accepts page offsets for qualified deletes. Materialize
an HTUP for scalar retry only when a batch claim fails.
Only UPDATE admits multiple pages. Keep distinct blocks increasing within each batch
so a private page is never published twice from the same validation."
  (when delete-tids-p (assert (= page-limit 1)))
  (let (;; UPDATE claims every source page before publishing any of them.
        ;; Give those retired vectors and the heap/VM pair room to survive
        ;; until the next group without growing the frontend's idle pool.
        (*wal-dirty-page-recycle-pool*
          (if (= page-limit 1) *wal-dirty-page-recycle-pool*
              (make-array (+ page-limit 2) :fill-pointer 0 :initial-element nil)))
        (block nil)
        (candidates nil)
        (candidate-origins nil)
        (presence nil)
        (size 0)
        (pages 0)
        (published 0))
    (labels ((flush ()
               (when candidates
                 (check-for-interrupts)
                 (setf candidates (nreverse candidates)
                       candidate-origins (nreverse candidate-origins))
                 (detach-select-index-scans)
                 (if (funcall publish block candidates)
                     (incf published size)
                     (let ((*query-row-presence* presence))
                       (if (htup-p (first candidates))
                           (loop for candidate in candidates
                                 for origins in candidate-origins
                                 do (let ((*query-row-origins* origins))
                                      (funcall scalar candidate #() (htup-values candidate) nil)))
                           (let ((*query-row-origins* nil))
                             (dolist (offnum candidates)
                               (funcall scalar (make-htup :block block :offnum offnum) #() nil nil))))))
                 (setf candidates nil candidate-origins nil size 0 pages 0 block nil)))
             (enqueue (candidate-block candidate)
               ;; Stop at a page boundary once half full to avoid splitting dense pages.
               (when (or (= size +dml-page-batch-size+)
                         (and candidates (/= block candidate-block)
                              (or (< candidate-block block) (= pages page-limit)
                                  (>= size (ash +dml-page-batch-size+ -1)))))
                 (flush))
               (unless (and candidates (= block candidate-block)) (incf pages))
               (setf block candidate-block
                     presence *query-row-presence*)
               (incf size)
               (push candidate candidates)
               (when (htup-p candidate) (push *query-row-origins* candidate-origins))
               nil))
      (stream-joined-dml-candidates
       prepared table
       (lambda (candidate source environment modified-p)
         (if (and inline-only-p
                  (or (logtest +heap-hasexternal+ (htup-infomask candidate))
                      (htup-physical-compressed candidate)))
             (progn
               (flush)
               (funcall scalar candidate source environment modified-p))
             (enqueue (htup-block candidate) candidate)))
       toast-demand decode-through t
       (when delete-tids-p
         (lambda (candidate-block offnum)
           (check-for-interrupts)
           (enqueue candidate-block offnum))))
      (flush))
    published))
(defun delete-page-batch-plan (prepared where columns)
  "Check a DELETE predicate and an optional projection before grouping rows.
Only direct references to the deleted row can use its scan image. Expressions,
whole rows and procedural receivers need the normal per-row evaluation order.
Return the last column to decode and a projector for the private result spool."
  (multiple-value-bind (eligible last) (batch-integer-qualification-p where)
    (when eligible
      (let ((targets (getf prepared :returning)))
        (cond ((null targets) (values t last))
              ((and *dml-returning-spool* (not *dml-returning-receiver*)
                    (not *datum-origin-capture*)
                    (loop for target in targets
                          for expr = (getf target :expr)
                          always (and (eq (first expr) :col)
                                      (<= 1 (second expr) (length columns))
                                      (setf last (max last (1- (second expr)))))))
               (values t last (bind-slot-projection targets))))))))
(defun delete-dml-page-batches (prepared table relfilenode xid scalar last-slot toast-demand project)
  "Publish qualified DELETE candidates by heap page, with scalar rechecks on rejection.
A successful claim certifies the exact snapshot TIDs. Only then project
the old values in scan order, as ExecDelete does after deleting a row."
  ;; A sparse DELETE can dirty one page per row. Recycle spilled pages
  ;; even if no TOAST chunk requires a second write.
  (with-wal-write-scratch
    (let ((cid (backend-command-id *backend*))
          (toast-columns (when toast-demand (pg-class-columns table))))
      (map-dml-page-batches
       prepared table scalar
       (lambda (block candidates)
         (multiple-value-bind (accepted pointers)
             (heapam-delete-page-candidates relfilenode block candidates xid cid :toast-columns toast-columns)
           (when pointers
             (delete-batched-toast-pointers table pointers xid cid))
           (when (and accepted project)
             (dolist (candidate candidates)
               (query-row-spool-append *dml-returning-spool*
                                       (funcall project (htup-values candidate) nil))))
           accepted))
       toast-demand :delete-tids-p (null project) :inline-only-p project :decode-through
       (when (and (< (1+ last-slot) (length (pg-class-columns table)))
                  (not (and project (pg-class-indexes table))))
         last-slot)))))

(defun claim-merge-target (prepared table rel xid cid kind candidate source arm environment prepare-change claim-snapshot)
  "Claim a target for UPDATE or DELETE, selecting the arm again on a newer version.
Return the claimed row, its TID, selected arm, publications and any unmatched transition."
  (let ((still-matches-p t))
    (multiple-value-bind (claimed tuple block off status publications)
        (heapam-delete-tid
         rel (getf prepared :columns) (htup-block candidate) (htup-offnum candidate) xid cid
         (lambda (replacement)
           (materialize-select-tuple table replacement *current-snapshot*)
           (setf environment (concatenate 'vector (htup-values replacement) source))
           (let ((*query-row-origins* (and *datum-origin-capture*
                                           (dml-target-row-origins replacement environment))))
             (setf still-matches-p
                   (or (eq kind :not-matched-by-source)
                       (call-with-dml-expression-evaluation
                        (lambda () (true-p (eval-expr (getf prepared :on) environment))))))
             (when still-matches-p
               (setf arm (select-merge-when-clause (getf prepared :arms) kind environment))
               (member (getf arm :action) '(:update :delete)))))
         (when (logical-capture-xid-needed-p xid)
           (lambda ()
             (when (eq (getf arm :action) :delete)
               (logical-capture-publications (list table) :delete))))
         t candidate
         (lambda (physical)
           (funcall prepare-change physical arm environment))
         t claim-snapshot)
      (check-heapam-write-status status tuple xid cid)
      (case status
        (:self-modified
         (error 'pg-error :sqlstate "21000" :message "MERGE command cannot affect row a second time"
                          :hint "Ensure that not more than one source row matches any one target row."))
        (:concurrent-delete
         (when (eq kind :matched)
           (values nil nil nil nil nil :not-matched-by-target)))
        (:recheck-failed
         (unless still-matches-p
           (values tuple block off nil nil :no-longer-matched)))
        (otherwise
         (when claimed (values tuple block off arm publications nil)))))))

(defun call-with-changing-targets (stream prepared function)
  "Report a single UPDATE or DELETE command across every source heap.
The callback keeps the leaf identity with each tuple and returns the
number of rows it changed, including moves."
  (call-with-dml-subqueries
   prepared
   (lambda (table rel xid)
     (let* ((returning (getf prepared :returning))
            (mode (and *partition-routing* (partition-update-mode *partition-routing* prepared)))
            (prepared (if mode (list* :partition-update-mode mode prepared) prepared)))
       (send-dml-returning-description stream returning)
       (let ((count (map-dml-targets prepared function table rel xid)))
         (when *partition-routing* (note-partition-changes *partition-routing*))
         (finish-dml-command stream returning
                             (format nil "~a ~a" (getf prepared :dml-type) count) count))))))

(defun move-claimed-dml-tuple (table tuple xid cid new slots)
  "The source deletion already carries the move marker. Retire its TOAST
values and insert fully materialized data into the destination. Never
reuse a source TOAST pointer or exclude its TID from a destination index."
  (delete-tuple-toast-values table tuple xid cid)
  (materialize-select-tuple table tuple *current-snapshot*)
  (multiple-value-bind (destination target physical)
      (checked-insert-target (partition-routing-parent *partition-routing*)
                             (partition-parent-row slots new))
    (multiple-value-bind (block off) (insert-dml-row destination physical nil cid)
      (incf (partition-target-inserted target))
      (values block off destination))))

(defun exec-delete-subqueries (stream ast &optional cascade-p crosscheck)
  (let* ((prepared (dml-execution-preparation ast))
         (cid (backend-command-id *backend*))
         (where (or (getf prepared :dml-row-where) (getf prepared :where))))
    (call-with-changing-targets
     stream prepared
     (lambda (prepared table rel xid target)
       (let* ((columns (pg-class-columns table))
              (slots (getf prepared :partition-slots))
              (count 0)
              (references (referencing-foreign-keys table))
              (toast-demand (unless (or slots references crosscheck)
                              (simple-delete-toast-demand prepared table where)))
              (prepared-changes nil)
              (key-changes nil))
         (labels ((evaluation-tuple (tuple)
                    ;; Heap deletion still needs the original physical TOAST pointers.
                    (if (pg-class-toast table)
                        (let ((copy (copy-htup tuple)))
                          (setf (htup-values copy) (copy-seq (htup-values tuple))
                                (htup-origins copy) (copy-seq (htup-origins tuple))
                                (htup-physical-compressed copy)
                                (copy-seq (htup-physical-compressed tuple)))
                          copy)
                        tuple))
                  (delete-candidate (candidate source environment modified-p)
                    (declare (ignore environment))
                    (check-for-interrupts)
                    (detach-select-index-scans)
                    (unless modified-p
                      (setf prepared-changes nil)
                      (multiple-value-bind (deleted tuple block off status publications)
                          (heapam-delete-tid
                           rel columns (htup-block candidate) (htup-offnum candidate) xid cid
                           ;; Recheck the latest target with the original matched source, like
                           ;; EPQ's nonlocking source rowmarks.
                           (lambda (tuple)
                             (let ((evaluation (evaluation-tuple tuple)))
                               (materialize-select-tuple
                                table evaluation *current-snapshot* :demand toast-demand
                                :retain-external-p (not (null toast-demand)))
                               (call-with-dml-expression-evaluation
                                (lambda ()
                                  (or (null where)
                                      (true-p (eval-expr
                                               where (concatenate 'vector (partition-parent-row slots (htup-values evaluation)) source))))))))
                           (when (logical-capture-xid-needed-p xid)
                             (lambda () (logical-capture-publications (list table) :delete)))
                           t candidate
                           (when (or references crosscheck)
                             (lambda (tuple)
                               (check-foreign-key-action-snapshot tuple crosscheck)
                               (when references
                                 (setf prepared-changes
                                       (lock-foreign-key-parent-change table references
                                                                       (evaluation-tuple tuple)))))))
                        (declare (ignore block off))
                        (check-heapam-write-status status tuple xid cid)
                        (when deleted
                          (setf key-changes (nreconc prepared-changes key-changes))
                          (delete-tuple-toast-values table tuple xid cid)
                          (when (or (null toast-demand)
                                    (logical-note-xid-mutation-needs-capture-p xid))
                            (materialize-select-tuple table tuple *current-snapshot*)
                            (logical-note-row-change :delete table :old-values (htup-values tuple)
                                                     :publication-selection publications))
                          (emit-dml-returning stream (getf prepared :returning) (htup-values tuple)
                                              :old-values (htup-values tuple) :new-values nil :source-values source
                                              :row-identities (getf prepared :returning-identities) :old-table table
                                              :partition-slots slots)
                          (incf count))
                        deleted))))
           (if (and cascade-p (null crosscheck) (null references) (null (pg-class-toast table))
                    (not (logical-capture-xid-needed-p xid)))
               (let ((batched (delete-cascade-candidates prepared table rel xid #'delete-candidate)))
                 (incf count batched))
               (multiple-value-bind (batchable-p last-slot project)
                   (and (null slots) (null crosscheck) (null references)
                        (or (null (pg-class-toast table))
                            (and (not cascade-p) (or toast-demand (getf prepared :returning))))
                        (null (getf prepared :dml-source-plan))
                        (delete-page-batch-plan prepared where columns))
                 (if (and batchable-p (not (logical-capture-xid-needed-p xid)))
                     (incf count
                           (delete-dml-page-batches prepared table rel xid #'delete-candidate
                                                    last-slot toast-demand project))
                     (stream-joined-dml-candidates prepared table #'delete-candidate toast-demand)))))
         (check-foreign-key-parent-changes table (nreverse key-changes) nil)
         (if target
             (incf (partition-target-deleted target) count)
             (note-maintenance-changes rel 0 0 count))
         count)))))

(defun simple-update-toast-demand (prepared table xid)
  "Return required slots for a narrow UPDATE, or NIL for full fetch."
  (when (or (getf prepared :dml-source) (getf prepared :dml-source-plan)
            (getf prepared :ctes) (getf prepared :sublinks)
            (getf prepared :dml-one-time-quals))
    (return-from simple-update-toast-demand nil))
  (let* ((slots nil)
         (width (length (pg-class-columns table)))
         (sets (getf prepared :sets))
         (slot-limit width)
         (identity (when (logical-capture-xid-needed-p xid)
                     (with-write-lock (logical-table-replica-identity table)))))
    (when (and (logical-capture-xid-needed-p xid) (null identity))
      (return-from simple-update-toast-demand nil))
    (dolist (slot identity)
      (unless (and (integerp slot) (<= 1 slot width))
        (return-from simple-update-toast-demand nil))
      (pushnew slot slots))
    (labels ((demand-column (slot)
               (when (and (integerp slot) (<= 1 slot slot-limit) (plusp width))
                 (pushnew (1+ (mod (1- slot) width)) slots)
                 t))
             (walk (expression)
               (walk-toast-demand-expression expression #'demand-column :update)))
      (let ((where (or (getf prepared :dml-row-where) (getf prepared :where))))
        (unless (and (or (null where) (walk where))
                     (every (lambda (assignment)
                              (and (consp (cdr assignment)) (walk (cdr assignment))))
                            sets))
          (return-from simple-update-toast-demand nil)))
      ;; CHECK expressions use the new row. RETURNING sees current, OLD, and NEW
      ;; row vectors consecutively; each reference demands the same table slot.
      (unless (every (lambda (check) (and (listp check) (walk (getf check :expression))))
                     (pg-class-checks table))
        (return-from simple-update-toast-demand nil))
      (setf slot-limit (* 3 width))
      (unless (every (lambda (target) (and (listp target) (walk (getf target :expr))))
                     (getf prepared :returning))
        (return-from simple-update-toast-demand nil))
      ;; Assigned columns, every index key, and all referenced inputs stay logical.
      (dolist (assignment sets)
        (pushnew (pg-column-attnum (car assignment)) slots))
      ;; A concurrent build can become ready after demand capture.
      ;; Its first writer census prevents a later definition from
      ;; reaching that state until this writer has finished.
      (let ((indexes (with-catalog-read-lock (table-indexes table nil #'pg-index-live-p))))
        (dolist (index indexes)
          (dolist (slot (index-build-input-columns index))
            (unless (and (integerp slot) (<= 1 slot width))
              (return-from simple-update-toast-demand nil))
            (pushnew slot slots))))
      (when (< (length slots) width) (cons table slots)))))

(defun dml-target-row-origins (tuple environment &optional slots)
  "Replace target origins while retaining the matched source row's origins."
  (let* ((target-width (length (or slots (htup-values tuple))))
         (source-origins (and *query-row-origins*
                              (subseq *query-row-origins* target-width))))
    (dml-row-origins tuple source-origins environment slots)))

(defun dml-reuse-matching-external-descriptors (table tuple new descriptors reuse snapshot)
  "Reuse only descriptors identical to the attribute of the claimed old tuple."
  (let ((old-values (htup-values tuple)) (materialized nil)
                                         (columns (pg-class-columns table)))
    (loop for descriptor across descriptors for i from 0
          for pointer = (aref old-values i)
          when (and descriptor (not (pg-column-dropped-p (aref columns i)))
                    (heap-external-varlena-p pointer)
                    (equalp descriptor (heap-encode-external-varlena pointer)))
            do (unless materialized
                 (let ((*datum-origin-capture* nil))
                   (setf materialized
                         (htup-values
                          (materialize-select-tuple table (make-htup :values (copy-seq old-values)) snapshot)))))
               (let ((column (aref columns i)))
                 (when (equalp (aref (nth-value 2 (heap-tuple-layout (vector (aref new i)) (vector column))) 0)
                               (aref (nth-value 2 (heap-tuple-layout (vector (aref materialized i)) (vector column))) 0))
                   (setf (aref reuse i) pointer)))))
  reuse)

(defun replace-claimed-dml-tuple (table tuple old-block old-offnum xid new assignments
                                  compressed descriptors snapshot &key toast-demand command-id)
  "Replace a deleted, claimed tuple, keeping reused TOAST and publishing one logical update."
  (let ((reuse (unchanged-tuple-toast-pointers tuple assignments table new snapshot))
        (rel (pg-class-relfilenode table)))
    (dml-reuse-matching-external-descriptors table tuple new descriptors reuse snapshot)
    (delete-tuple-toast-values table tuple xid (or command-id (backend-command-id *backend*)) reuse)
    (materialize-select-tuple table tuple snapshot
                              :demand toast-demand :retain-external-p (not (null toast-demand)))
    (let ((old-compressed (unchanged-tuple-compressed-values tuple assignments new)))
      (dotimes (i (length compressed))
        (cond ((aref reuse i) (setf (aref compressed i) nil))
              ((and old-compressed (null (aref compressed i)))
               (setf (aref compressed i) (aref old-compressed i))))))
    (multiple-value-bind (block off publications)
        (insert-tuple-with-unique
         table new :exclude-tid (cons old-block old-offnum)
         :toast-reuse reuse :compressed-reuse compressed :publication-kind :update :command-id command-id
         :on-success
         (lambda (next-block next-offnum)
           (unless (heapam-set-ctid rel old-block old-offnum next-block next-offnum)
             (ereport "XX000" "could not link updated heap tuple"))))
      (logical-note-row-change
       :update table :old-values (htup-values tuple) :new-values new
       :toast-reuse reuse :publication-selection publications
       :full-new-values
       (when toast-demand
         (lambda ()
           (let ((values (copy-seq new)))
             (loop for pointer across reuse for i from 0
                   when (heap-external-varlena-p (aref values i))
                     do (unless pointer (error "missing claimed TOAST reuse pointer"))
                        (setf (aref values i) pointer))
             (htup-values (materialize-select-tuple table (make-htup :values values) snapshot))))))
      (values block off))))

(defun batch-integer-update-assignment-p (assignment)
  "Only speculate built-in integer expressions with no statement-visible effects.
Arithmetic and narrowing can still fail, requiring scalar replay in row order."
  (labels ((safe-p (form)
             (and (consp form) (member (expr-type form) '(:int2 :int4 :int8))
                  (case (first form)
                    ((:col :const) t)
                    (:cast (safe-p (second form)))
                    (:binop (and (member (second form) '("+" "-" "*") :test #'equal)
                                 (safe-p (third form)) (safe-p (fourth form))))))))
    (let ((expression (cdr assignment)))
      (and (member (pg-column-type (car assignment)) '(:int2 :int4 :int8))
           (consp expression) (eq (first expression) :assignment)
           (safe-p (second expression))))))

(defun make-inline-update-workspace (columns xid)
  "Pair a statement's heap writer with its bounded successor slots."
  (let* ((width (length columns))
         (layout (cons (make-array width) (make-array width))))
    (cons (make-inline-insert-writer columns xid (backend-command-id *backend*) layout)
          (make-array +dml-page-batch-size+ :initial-element nil))))

(defun prepare-inline-update-rows (table candidates sets xid &optional workspace)
  "Form inline successor rows before locking. External or compressed values
require the scalar path to preserve their physical representation.
Each slot owns its values through index preparation and its tuple bytes
until heap publication. Entries expire at the next use of WORKSPACE.
Scalar replay always reads the original candidates."
  (let ((destination nil)
        (write-row (car workspace))
        (buffers (cdr workspace))
        (columns (pg-class-columns table))
        (cid (backend-command-id *backend*))
        (*query-row-origins* nil))
    (handler-case
        (loop for tuple in candidates
              for i from 0
              for old = (htup-values tuple)
              for row = (when buffers
                          (or (svref buffers i)
                              (setf (svref buffers i) (list (make-array (length columns)) nil))))
              for values = (multiple-value-bind (values compressed origins moving-p)
                               (subquery-update-values table sets old old (first row))
                             (declare (ignore compressed origins))
                             ;; Speculate only for pure assignments and constraints.
                             ;; Any row error replays in scalar claim order below.
                             (let ((target (when moving-p
                                             (nth-value 1 (checked-insert-target
                                                           (partition-routing-parent *partition-routing*) values)))))
                               (when (and (plusp i) (not (eq destination target)))
                                 (return nil))
                               (setf destination target))
                             values)
              for bytes = (when (inline-insert-values-p values write-row)
                            (if write-row
                                (funcall write-row values (second row))
                                (form-heap-tuple values columns xid 0 cid 0 0 nil)))
              unless (and bytes (<= (length bytes) +toast-tuple-target+))
                do (return nil)
              collect (if row
                          (progn (setf (second row) bytes) row)
                          (list values bytes)) into rows
              finally (return (values rows destination)))
      (pg-error (condition)
        (unless (batch-replayable-row-error-p condition) (error condition))
        nil))))

(defun update-inline-index-entry (table rel xid node key leaf tid attnum value sets)
  "Replace the sole candidate under the index lease. Use the same
heap claim and savepoint journal as a page batch. If the tuple needs
TOAST, a lock wait or a recheck, leave it untouched for scalar execution."
  (when (heapam-tid-visible-p rel (car tid) (cdr tid) *current-snapshot*)
    (let ((tuple (heapam-get-tuple rel (car tid) (cdr tid) (pg-class-columns table))))
      (when (and tuple (zerop (htup-xmax tuple))
                 (not (logtest +heap-hasexternal+ (htup-infomask tuple)))
                 (not (htup-physical-compressed tuple))
                 (eql value (aref (htup-values tuple) (1- attnum))))
        (let* ((candidates (list tuple))
               (rows (prepare-inline-update-rows table candidates sets xid))
               (next (when rows
                       (first (heapam-update-page-candidates
                               rel candidates (list (second (first rows))) xid
                               (backend-command-id *backend*))))))
          ;; Once the heap is changed an index failure must abort, never retry.
          (when next
            (btree-insert-unlocked node key (car next) (cdr next) leaf)
            1))))))

(defun index-version-retired-before-snapshot-p (rel block offset xid snapshot)
  "Skip only a version deleted by a transaction committed before SNAPSHOT.
Uniqueness alone is insufficient here. An old snapshot may still see a
version whose deletion committed while the statement waited for the lock."
  (multiple-value-bind (xmin xmax) (heapam-get-tuple-xids rel block offset)
    (and xmin (plusp xmax) (/= xmax xid)
         (< xmax (snapshot-xmax snapshot))
         (not (member xmax (snapshot-xip snapshot) :test #'=))
         (xid-committed-p xmax))))

(defun try-inline-unique-update (table rel xid index attnum value sets)
  "Use one index descent for lookup, uniqueness and insertion when the
sole unique key stays unchanged. Resolve extra TIDs only when all but one
were already retired at statement start. Return a count or NIL for replay."
  (unless (and (integerp value)
               (usable-plain-unique-index-p index)
               (not (index-stores-tuple-p index))
               (equal (pg-index-columns index) (list attnum))
               (notany (lambda (set) (= attnum (pg-column-attnum (car set)))) sets)
               (notany #'btree-read-lease-active-p *btree-read-leases*))
    (return-from try-inline-unique-update nil))
  (let* ((type (pg-column-type (aref (pg-class-columns table) (1- attnum))))
         (node (pg-index-relfilenode index))
         (*relation-acquisition-deadlock-check-at* :unarmed))
    (unless (and (member type '(:int2 :int4 :int8))
                 (index-key-value-fits-p value type type))
      (return-from try-inline-unique-update nil))
    (detach-select-index-scans)
    (with-btree-relation-locks ((list node))
      (unless (and (eql node (pg-index-relfilenode index))
                   (insert-indexes-current-p table (list index)))
        (return-from try-inline-unique-update nil))
      (let ((key (encode-index-key (list value) (list type)))
            (tid nil)
            (retained-p nil)
            (seen 0))
        ;; Delay heap probes until there is a second entry. Once a TID
        ;; cannot be skipped, test only its successors. Bound the work
        ;; under the B-tree lease like an ordinary DML batch.
        (labels ((retired-p (block off)
                   (index-version-retired-before-snapshot-p rel block off xid *current-snapshot*))
                 (ambiguous-p (block off)
                   (cond ((> (incf seen) +dml-page-batch-size+) t)
                         ((null tid) (setf tid (cons block off)) nil)
                         ((and (not retained-p) (retired-p (car tid) (cdr tid)))
                          (setf (car tid) block (cdr tid) off) nil)
                         (t (setf retained-p t)
                            (not (retired-p block off))))))
          (multiple-value-bind (fallback-p leaf)
              (call-with-btree-equal-tid-probe-unlocked
               node (lambda (probe) (funcall probe key #'ambiguous-p)))
            (cond (fallback-p nil)
                  ((null tid) 0)
                  (t (update-inline-index-entry table rel xid node key leaf tid attnum value sets)))))))))

(defun inline-update-assignment-p (assignment)
  "Speculate only on pure expressions over inline inputs. Direct copies
and typed constants use the column codec admitted by the caller. Leave
typmod errors and out-of-line results to scalar replay in row order."
  (flet ((concat-input-p (operand)
           (or (eq (first (varchar-text-column-argument operand)) :col)
               (and (eq (first operand) :const) (stringp (second operand))
                    (<= (length (second operand)) +toast-tuple-target+)))))
    (or (batch-integer-update-assignment-p assignment)
        (let* ((expr (cdr assignment))
               (input (and (consp expr) (eq :assignment (first expr)) (second expr)))
               (type (pg-column-type (car assignment))))
          (and (consp input)
               (if (member type '(:text :varchar :bpchar))
                   (or (and (member (first input) '(:col :const))
                            (member (expr-type input) '(:text :varchar :bpchar)))
                       (inline-text-concat-p input #'concat-input-p))
                   (and (member (first input) '(:col :const))
                        (eq type (expr-type input)))))))))

(defun publish-inline-partition-moves (rel block xid candidates rows destination scratch)
  "Move a homogeneous page group. Validate the entire source page first.
Release its lock before taking any destination lock. After the claim only
the insert can fall back, since the deletes and their undo are public."
  (let* ((heap (partition-target-table destination))
         (node (pg-class-relfilenode heap))
         (indexes (capture-insert-indexes heap)))
    (when (and (every #'literal-insert-batch-index-p indexes)
               (heapam-delete-page-candidates rel block candidates xid
                                              (backend-command-id *backend*) :moving-p t))
      (unless (publish-indexed-insert-batch heap node xid indexes rows
                                            :inline-toast-p t :branch-scratch scratch :group-leaves-p t)
        (dolist (row rows)
          (check-for-interrupts)
          (insert-tuple-with-unique heap (first row))))
      (incf (partition-target-inserted destination) (length rows))
      t)))

(defun stream-update-candidates (prepared table rel xid scalar toast-demand row-effects-p &optional target)
  "Batch independent inline versions. Scalar execution owns any waits, row
rechecks, logical capture, referential actions and RETURNING evaluation."
  (let* ((sets (getf prepared :sets))
         (mode (getf prepared :partition-update-mode))
         (moved 0)
         (where (or (getf prepared :dml-row-where) (getf prepared :where)))
         (eligible
           (and (not row-effects-p) (not (getf prepared :partition-slots))
                (not (logical-capture-xid-needed-p xid))
                (not (pg-class-checks table))
                (not (eq mode :scalar))
                (notany (lambda (key) (getf prepared key))
                        '(:returning :dml-source :dml-source-plan :ctes :sublinks
                          :dml-one-time-quals :correlated-set-subplans))
                (batch-integer-qualification-p where)
                (every #'inline-update-assignment-p sets)
                (every (lambda (column)
                         (and (not (pg-column-dropped-p column))
                              (inline-batch-column-p column)))
                       (pg-class-columns table))))
         (indexes (when eligible (capture-insert-indexes table))))
    (multiple-value-bind (attnum value) (equality-column-constant where)
      (when (and (null mode) attnum indexes (null (rest indexes)))
        (let ((count (try-inline-unique-update table rel xid (first indexes) attnum value sets)))
          (when count
            (when target (incf (partition-target-updated target) count))
            (return-from stream-update-candidates count))))
      (if (and eligible (not attnum) (every #'literal-insert-batch-index-p indexes))
          (let ((scratch (when (or indexes mode) (make-buf-spill-read-cache :spill-only-p t)))
                (workspace (make-inline-update-workspace (pg-class-columns table) xid)))
            (flet ((publish (block candidates)
                     (when (rest candidates)
                       (multiple-value-bind (rows destination)
                           (prepare-inline-update-rows table candidates sets xid workspace)
                         (when rows
                           (cond ((null destination)
                                  (publish-indexed-insert-batch table rel xid indexes rows
                                                                :inline-toast-p t :branch-scratch scratch
                                                                :update-candidates candidates))
                                 ((and (eq mode :move)
                                       (publish-inline-partition-moves
                                        rel block xid candidates rows destination scratch))
                                  (incf moved (length rows)))))))))
              (let ((count (map-dml-page-batches prepared table scalar #'publish toast-demand
                                                 :inline-only-p t :page-limit (if mode 1 8))))
                (when target
                  (incf (partition-target-updated target) (- count moved))
                  (incf (partition-target-deleted target) moved))
                count)))
          (progn
            (stream-joined-dml-candidates prepared table scalar toast-demand)
            0)))))

(defun exec-update-subqueries-body (stream ast &optional crosscheck)
  (let* ((*datum-origin-capture* t)
         (*query-row-origins* nil)
         (prepared (dml-execution-preparation ast))
         (cid (backend-command-id *backend*))
         (where (or (getf prepared :dml-row-where) (getf prepared :where))))
    (call-with-changing-targets
     stream prepared
     (lambda (prepared table rel xid target)
       (let* ((columns (pg-class-columns table))
              (slots (getf prepared :partition-slots))
              (sets (getf prepared :sets))
              (count 0)
              (references (referencing-foreign-keys table))
              (child-probes (prepare-child-foreign-key-probes table))
              (toast-demand (unless (or references child-probes *partition-routing*)
                              (simple-update-toast-demand prepared table xid)))
              (prepared-changes nil)
              (key-changes nil)
              (key-references nil))
         (flet ((update-candidate (candidate source environment modified-p)
                  (check-for-interrupts)
                  ;; Project every qualifying match before suppressing duplicate mutations,
                  ;; as C evaluates the plan output before TM_SelfModified handling.
                  (multiple-value-bind (new compressed descriptors moving-p)
                      (call-with-dml-expression-evaluation
                       (lambda ()
                         (let ((*query-row-origins* (dml-target-row-origins candidate environment slots)))
                           (subquery-update-values table sets (htup-values candidate) environment))))
                    (unless modified-p
                      (setf prepared-changes nil)
                      (multiple-value-bind (deleted tuple old-block old-offnum status)
                          (heapam-delete-tid
                           rel columns (htup-block candidate) (htup-offnum candidate) xid cid
                           (lambda (tuple)
                             (materialize-select-tuple table tuple *current-snapshot*
                                                       :demand toast-demand :retain-external-p (not (null toast-demand)))
                             (call-with-dml-expression-evaluation
                              (lambda ()
                                ;; EPQ replaces only the target version; the matched source values
                                ;; remain those captured by the original candidate.
                                (let* ((row (partition-parent-row slots (htup-values tuple)))
                                       (environment (concatenate 'vector row source))
                                       (*query-row-origins* (dml-target-row-origins tuple environment slots)))
                                  (when (or (null where) (true-p (eval-expr where environment)))
                                    (multiple-value-setq (new compressed descriptors moving-p)
                                      (subquery-update-values table sets (htup-values tuple) environment))
                                    t)))))
                           nil t candidate
                           (when (or references crosscheck)
                             (lambda (tuple)
                               (check-foreign-key-action-snapshot tuple crosscheck)
                               (setf prepared-changes
                                     (when references
                                       (lock-foreign-key-parent-change table references tuple new)))))
                           nil nil (when target (lambda () moving-p)))
                        (check-heapam-write-status status tuple xid cid)
                        (when deleted
                          (setf key-changes (nreconc prepared-changes key-changes))
                          (multiple-value-bind (block off moved-to)
                              (if moving-p
                                  (move-claimed-dml-tuple table tuple xid cid new slots)
                                  (replace-claimed-dml-tuple table tuple old-block old-offnum xid new sets
                                                             compressed descriptors *current-snapshot*
                                                             :toast-demand toast-demand :command-id cid))
                            (when child-probes
                              (setf key-references
                                    (nconc (lock-foreign-key-child-references
                                            table child-probes new (list block off cid)
                                            (htup-values tuple) (eql (htup-xmin tuple) xid))
                                           key-references)))
                            (emit-dml-returning stream (getf prepared :returning) new
                                                :old-values (htup-values tuple) :new-values new :source-values source
                                                :row-identities (getf prepared :returning-identities) :old-table table
                                                :new-table (or moved-to table) :partition-slots slots))
                          (when target
                            (if moving-p
                                (incf (partition-target-deleted target))
                                (incf (partition-target-updated target))))
                          (incf count))
                        deleted)))))
           (let ((batched (stream-update-candidates prepared table rel xid #'update-candidate toast-demand
                                                    (or references child-probes crosscheck) target)))
             (incf count batched)))
         (check-foreign-key-child-references table key-references)
         (check-foreign-key-parent-changes table (nreverse key-changes) t)
         (unless target (note-maintenance-changes rel 0 count 0))
         count)))))

(defun exec-update-subqueries (stream ast &optional crosscheck)
  ;; A move can probe many destination leaves. Reuse the INSERT workspace
  ;; across the statement. Equality callbacks isolate any nested probes.
  (let ((*btree-equality-probe-pages* (make-btree-equality-probe-workspace)))
    (call-with-maintenance-statement (lambda () (exec-update-subqueries-body stream ast crosscheck)))))

(defun exec-merge-body (stream ast)
  (let* ((*datum-origin-capture* t)
         (*query-row-origins* nil)
         (prepared (dml-execution-preparation ast))
         (returning (getf prepared :returning))
         (row-identities (getf prepared :returning-identities)))
    (call-with-dml-subqueries
     prepared
     (lambda (table rel xid)
       (let* ((arms (getf prepared :arms))
              (actions (mapcar (lambda (arm) (getf arm :action)) arms))
              (target (first (select-scope-relations (getf prepared :scope))))
              (target-presence (vector (select-relation-identity target)))
              (target-width (length (getf prepared :columns)))
              (source-width (select-scope-width (getf (getf prepared :dml-source) :scope)))
              (references (when (intersection actions '(:update :delete))
                            (referencing-foreign-keys table)))
              (child-probes (when (intersection actions '(:insert :update))
                              (prepare-child-foreign-key-probes table)))
              (key-references nil) (updated-keys nil) (deleted-keys nil)
              (inserts 0) (updates 0) (deletes 0)
              (cid (backend-command-id *backend*)))
         (send-dml-returning-description stream returning)
         (labels ((record-child (values block off &optional old own-p)
                    (when child-probes
                      (setf key-references
                            (nconc (lock-foreign-key-child-references
                                    table child-probes values (list block off cid) old own-p)
                                   key-references))))
                  (insert-action (arm source environment)
                    (multiple-value-bind (new block off) (merge-insert-row arm table environment cid)
                      (record-child new block off)
                      (incf inserts)
                      (emit-dml-returning stream returning new :new-values new :source-values source :action "INSERT" :row-identities row-identities)))
                  (dispatch (kind candidate source environment &optional claim-snapshot)
                    (let ((arm (select-merge-when-clause arms kind environment)))
                      (case (getf arm :action)
                        (:insert (insert-action arm source environment))
                        ((:update :delete)
                         (mutate-target kind candidate source arm environment claim-snapshot)))))
                  (mutate-target (kind candidate source arm environment claim-snapshot)
                    (detach-select-index-scans)
                    (let (new compressed descriptors parent-changes)
                      (multiple-value-bind (tuple block off selected publications transition)
                          (claim-merge-target
                           prepared table rel xid cid kind candidate source arm environment
                           (lambda (physical action values)
                             (let* ((old (subseq values 0 target-width))
                                    (sets (getf action :sets))
                                    (*query-row-origins*
                                      (dml-target-row-origins physical values)))
                               (when (eq (getf action :action) :update)
                                 (multiple-value-setq (new compressed descriptors)
                                   (call-with-dml-expression-evaluation
                                    (lambda () (subquery-update-values table sets old values)))))
                               (when references
                                 (let ((evaluated (copy-htup physical)))
                                   (setf (htup-values evaluated) old)
                                   (setf parent-changes
                                         (lock-foreign-key-parent-change table references evaluated new))))))
                           claim-snapshot)
                        (case transition
                          (:no-longer-matched
                           (let* ((absent (make-array source-width :initial-element +null+))
                                  (values (concatenate 'vector (htup-values tuple) absent))
                                  (*query-row-presence* target-presence)
                                  (*query-row-origins* (dml-row-origins tuple nil values)))
                             (dispatch :not-matched-by-source tuple absent values (backend-snapshot *backend*)))))
                        (when transition
                          (let* ((absent (make-array target-width :initial-element +null+))
                                 (values (concatenate 'vector absent source))
                                 (*query-row-presence*
                                   (remove (aref target-presence 0) *query-row-presence*))
                                 (*query-row-origins*
                                   (when *query-row-origins*
                                     (let ((origins (copy-seq *query-row-origins*)))
                                       (fill origins nil :end target-width)
                                       origins))))
                            (dispatch :not-matched-by-target nil source values)))
                        (case (getf selected :action)
                          (:update
                           (setf updated-keys (nreconc parent-changes updated-keys))
                           (multiple-value-bind (new-block new-off)
                               (replace-claimed-dml-tuple table tuple block off xid new (getf selected :sets)
                                                          compressed descriptors *current-snapshot* :command-id cid)
                             (materialize-select-tuple table tuple *current-snapshot*)
                             (record-child new new-block new-off (htup-values tuple) (eql (htup-xmin tuple) xid)))
                           (incf updates)
                           (emit-dml-returning stream returning new :old-values (htup-values tuple)
                                                                    :new-values new :source-values source :action "UPDATE" :row-identities row-identities))
                          (:delete
                           (setf deleted-keys (nreconc parent-changes deleted-keys))
                           (delete-tuple-toast-values table tuple xid cid)
                           (materialize-select-tuple table tuple *current-snapshot*)
                           (logical-note-row-change :delete table :old-values (htup-values tuple)
                                                    :publication-selection publications)
                           (incf deletes)
                           (emit-dml-returning stream returning (htup-values tuple)
                                               :old-values (htup-values tuple) :new-values nil :source-values source :action "DELETE" :row-identities row-identities)))))))
           (stream-merge-candidates prepared table source-width #'dispatch))
         (check-foreign-key-child-references table key-references)
         (check-foreign-key-parent-changes table (nreverse updated-keys) t)
         (check-foreign-key-parent-changes table (nreverse deleted-keys) nil)
         (note-maintenance-changes rel inserts updates deletes)
         (let ((count (+ inserts updates deletes)))
           (finish-dml-command stream returning (format nil "MERGE ~a" count) count)))))))

(defun exec-merge (stream ast)
  (with-dml-plan-retry
    (call-with-maintenance-statement (lambda () (exec-merge-body stream ast)))))
