;;;; Target column analysis, row assignments and coercion for mutations.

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
