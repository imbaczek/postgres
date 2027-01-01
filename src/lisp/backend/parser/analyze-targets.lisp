;;;; Target expansion and projection identity, including set-returning output.

(in-package #:pg)

(defun analyze-target (target table &optional preanalyzed)
  (let* ((ast (getf target :expr))
         (alias (getf target :alias))
         (resolved (or preanalyzed
                       (let ((*select-set-functions-allowed-p* t)) (analyze-expr ast table))))
         (direct-column (loop for expression = resolved then (third expression)
                              while (eq (first expression) :outer-ref)
                              finally (return (and (member (first expression) '(:col :tableoid)) expression))))
         (type (expr-type resolved))
         (typmod (expr-typmod resolved))
         (name (or alias (subquery-default-name resolved)
                   (target-default-name ast))))
    (list :expr resolved
          :name name
          :type type
          :typmod typmod
          :table-oid (or (and (eq type :record)
                              (getf (expression-named-row-metadata resolved) :table-oid))
                         (and direct-column (getf direct-column :table-oid))
                         0)
          :attnum (if direct-column
                      (or (getf direct-column :attnum)
                          (second direct-column))
                      0))))

(defun analyze-from-call (raw alias definitions scope &optional ordinality)
  "Analyze a top-level FROM call and attach any caller-supplied record descriptor."
  (let* ((analyzed (analyze-target (list :expr raw :alias alias) scope))
         (call (getf analyzed :expr))
         (properties (when (member (first call) '(:func :set-func)) (cdddr call)))
         (signature (getf properties :routine-signature))
         (stored-set-p (and (eq (first call) :set-func) signature))
         (declared-fields (getf properties :fields)))
    (when (if (eq (first call) :set-func)
              (some #'analyzed-expression-contains-set-p (third call))
              (analyzed-expression-contains-set-p call))
      (ereport "0A000" "set-returning functions must appear at top level of FROM"))
    (when stored-set-p
      (setf (getf (cdddr call) :materialize-routine-set-p) t))
    (when definitions
      (when ordinality
        (ereport "42601" "WITH ORDINALITY cannot be used with a column definition list"
                 :hint "Put the column definition list inside ROWS FROM()."))
      (cond ((not (eq (expr-type call) :record))
             (ereport "42601" "a column definition list is only allowed for functions returning \"record\""))
            ((getf properties :row-type-oid)
             (ereport "42601" "a column definition list is redundant for a function returning a named composite type"))
            (declared-fields
             (ereport "42601" "a column definition list is redundant for a function with OUT parameters"))
            ((null signature)
             (ereport "0A000" "caller-defined record results require a stored function")))
      (loop for (name) in definitions
            for tail on (cdr definitions)
            when (member name tail :key #'first :test #'equal)
              do (ereport "42701" "column name \"~a\" specified more than once" name))
      (setf (getf (cdddr call) :expected-record-fields) definitions))
    (if (eq (expr-type call) :record)
        (let ((fields (or definitions declared-fields))
              (record (if (eq (first call) :set-func) call (cons :single-record (cdr call)))))
          (unless fields
            (ereport "42601" "a column definition list is required for functions returning \"record\""))
          (loop for (name type modifier) in fields for position from 0
                for typmod = (or modifier -1)
                collect (list :expr (list :record-field record position :type type :typmod typmod)
                              :name (or name (format nil "column~d" (1+ position)))
                              :type type :typmod typmod :table-oid 0 :attnum 0)))
        (progn
          (when (caar declared-fields)
            (setf (getf analyzed :name) (caar declared-fields)))
          (setf (getf analyzed :scalar-function-p) t
                (getf analyzed :table-oid) 0
                (getf analyzed :attnum) 0)
          (list analyzed)))))

(defun analyze-from-function-target (target scope)
  "Expand an undecorated FROM unnest like transformRangeFunction in parse_clause.c.
ProjectSet advances the single-argument calls together and pads short arrays
with NULL. Qualified and decorated calls go through ordinary lookup."
  (let ((raw (second (getf target :expr)))
        (definitions (getf target :column-definitions)))
    (if (and (eq (first raw) :func) (equal (second raw) "unnest")
             (rest (third raw)) (null (cdddr raw)))
        (let ((columns
                (loop for arg in (third raw)
                      append (analyze-from-call (list :func "unnest" (list arg) :schema "pg_catalog")
                                                "unnest" nil scope))))
          ;; C resolves the component calls before checking the outer list.
          (when definitions
            (ereport "42601" "UNNEST() with multiple arguments cannot have a column definition list"))
          columns)
        (analyze-from-call raw (getf target :function-alias) definitions scope (getf target :ordinality)))))

(defun sql-composite-call-fields (raw scope)
  "Resolve fields without adding an executable call before the expanded fields."
  (when (eq (first raw) :single-record)
    (setf raw (second raw)))
  (unless (eq (first raw) :func)
    (ereport "42809" "expression is not a supported composite type"))
  (flet ((fields ()
           (let* ((*select-set-functions-allowed-p* t)
                  (call (analyze-expr raw scope)))
             (or (when (and (member (first call) '(:func :set-func))
                            (eq (expr-type call) :record))
                   (values (getf (cdddr call) :fields) nil))
                 (ereport "42809" "expression is not a supported composite type")))))
    (declare (dynamic-extent #'fields))
    (call-with-expression-probe scope #'fields :fields-only t)))

(defun expand-select-targets (targets scope)
  "Expand records before analysis, as C ExpandRowReference does with FieldSelect."
  (loop for target in targets for raw = (getf target :expr)
        append
        (cond
          ((eq (first raw) :whole-row)
           (qualified-star-targets (second raw) scope))
          ((getf target :qualified-star)
           (qualified-star-targets (getf target :qualified-star) scope))
          ((getf target :star)
           (cond ((typep scope 'select-scope)
                  (mapcar #'select-column-target (select-scope-columns scope)))
                 (scope
                  (mapcar #'select-column-target
                          (select-relation-columns
                           (make-select-relation :table scope :width (length (pg-class-columns scope))))))
                 (t (ereport "42601" "SELECT * requires a FROM clause"))))
          ((eq (first raw) :from-function)
           (analyze-from-function-target target scope))
          ((eq (first raw) :record-expand)
           ;; Each field gets a fresh analyzed expression while the raw
           ;; call site retains its identity across Parse and Bind.
           (let ((call (second raw)))
             (loop for (name type) in (sql-composite-call-fields call scope)
                   collect (list :expr (list :record-field
                                             (if (getf (cddr raw) :once)
                                                 (list :single-record call)
                                                 call) name)
                                 :alias name))))
          (t (list target)))))

(defun analyze-publication-table-call (name candidates arguments variadic)
  "Pack the text variadic input before constructing the registered record call."
  (check-record-set-call-context)
  (when (some #'analyzed-expression-contains-set-p arguments)
    (ereport "0A000" "nested set-returning functions are not supported"))
  ;; As in ParseFuncOrColumn, a fixed signature ignores the VARIADIC marker.
  (let* ((filtered
           (and (= 2 (length arguments))
                (or (eq (expr-type (first arguments)) :text-array)
                    (and (in-unknown-constant-p (first arguments))
                         (eq (second (first arguments)) +null+)
                         (member (expr-type (second arguments)) '(:oid :int2 :int4 :int8))))))
         (array
           (cond
             (filtered (if (eq (expr-type (first arguments)) :text-array)
                           (first arguments)
                           (list :const +null+ :type :text-array :typmod -1)))
             (variadic
              (unless (= 1 (length arguments))
                (ereport "42883" "function ~a(~a) does not exist" name (call-signature arguments)))
              (let ((argument (first arguments)))
                (cond ((eq (expr-type argument) :text-array) argument)
                      ((and (in-unknown-constant-p argument) (eq (second argument) +null+))
                       (list :const +null+ :type :text-array :typmod -1))
                      (t (ereport "42883" "function ~a(~a) does not exist" name (call-signature arguments))))))
             (t
              (unless arguments (ereport "42883" "function ~a() does not exist" name))
              (unless (every (lambda (argument) (member (expr-type argument) '(:text :varchar :name)))
                             arguments)
                (ereport "42883" "function ~a(~a) does not exist" name (call-signature arguments)))
              (list :array arguments :type :text-array :typmod -1)))))
    (let ((inputs (if filtered (list array (coerce-catalog-oid-argument (second arguments) name))
                      (list array))))
      (let ((call (make-record-set-call
                   (scalar-builtin-for-evaluation candidates (length inputs) (first inputs))
                   inputs)))
        (unless filtered
          (setf (getf (cdddr call) :variadic) t))
        call))))

(defun analyze-record-field (raw scope)
  (let* ((operand (let ((*select-live-whole-row-fields-p* nil))
                    (analyze-expr (second raw) scope)))
         (outer-p (eq (first operand) :outer-ref))
         (record (if outer-p (third operand) operand))
         (fields (getf (if (eq (first record) :row-constructor) (cddr record) (cdddr record))
                       :fields))
         (position (position (third raw) fields :key #'first :test #'string=)))
    (unless (eq (expr-type record) :record)
      (ereport "42809" "expression is not a composite type"))
    (unless position (ereport "42703" "record has no field \"~a\"" (third raw)))
    ;; A selected whole-row field is an ordinary attribute reference.
    (if (eq (first record) :whole-row)
        (select-outer-reference (nth position (third record)) (if outer-p (second operand) 0))
        (let ((field (list :record-field operand position
                           :type (second (nth position fields)) :typmod -1)))
          (when (eq (first record) :row-constructor)
            ;; FieldSelect exposes the field's collation at implicit strength.
            (annotate-expression-collation
             field (expr-collation (nth position (second record))) nil))
          field))))

(defun analyze-expanded-target (target scope)
  "Keep already analyzed star columns, including merged JOIN USING expressions."
  (if (getf target :type) (copy-list target) (analyze-target target scope)))

(defun analyze-targets (targets table)
  (mapcar (lambda (target) (analyze-expanded-target target table))
          (expand-select-targets targets table)))

(defun analyzed-expression-identical-p (left right)
  "Compare executable expressions while preserving aggregate transition slots."
  ;; ProjectSet sharing must not merge distinct volatile aggregate transitions.
  (cond ((and (sql-jsonb-p left) (sql-jsonb-p right))
         (string= (sql-jsonb-output left) (sql-jsonb-output right)))
        ((and (sql-decimal-p left) (sql-decimal-p right))
         (and (= (sql-decimal-scale left) (sql-decimal-scale right))
              (= (sql-decimal-coefficient left) (sql-decimal-coefficient right))))
        ((and (sql-expression-key-p left) (sql-expression-key-p right))
         (equal (sql-expression-key-value left) (sql-expression-key-value right)))
        ((and (consp left) (consp right))
         (and (analyzed-expression-identical-p (car left) (car right))
              (analyzed-expression-identical-p (cdr left) (cdr right))))
        (t (equal left right))))

(defun prepare-select-project-set (targets order input-width distinct-p &optional order-positions)
  "Match C's intermediate ProjectSet deduplication when SRFs need projection."
  (let* ((calls (make-array 0 :adjustable t :fill-pointer 0))
         (remaining-positions order-positions)
         (share-calls-p
           (some (lambda (expression)
                   (and (not (eq (first expression) :set-func))
                        (analyzed-expression-contains-set-p expression)))
                 (append (mapcar (lambda (target) (getf target :expr)) targets)
                         (unless distinct-p (mapcar #'car order))))))
    (labels ((lift (form reuse-p)
               (cond
                 ((atom form) form)
                 ((member (first form) '(:set-func :single-record))
                  (let ((position
                          (and (or reuse-p share-calls-p (eq (first form) :single-record))
                               (or (position form calls :test #'eq)
                                   (position form calls :test #'analyzed-expression-identical-p)))))
                    (unless position
                      (setf position (length calls))
                      (vector-push-extend form calls))
                    (list :col (+ input-width position 1) :type (expr-type form)
                          :typmod -1 :table-oid 0 :attnum 0 :set-function-expression form :row-type-oid (expression-named-row-type-oid form))))
                 ((member (first form) '(:subplan :outer-ref)) form)
                 (t (map-local-expression-operands
                     (lambda (operand) (lift operand reuse-p)) form)))))
      (let* ((result-targets
               (mapcar (lambda (target)
                         (let ((copy (copy-list target)))
                           (setf (getf copy :expr) (lift (getf copy :expr) nil))
                           copy))
                       targets))
             (result-order
               (if distinct-p order
                   (mapcar
                    (lambda (item)
                      (let* ((position
                               (if order-positions
                                   (pop remaining-positions)
                                   (or (position (car item) targets
                                                 :key (lambda (target) (getf target :expr)) :test #'eq)
                                       (position (car item) targets
                                                 :key (lambda (target) (getf target :expr))
                                                 :test #'selected-expression-equal-p))))
                             (expression (if position
                                             (annotate-expression-collation
                                              (list :sort-output (1+ position)
                                                    :type (getf (nth position result-targets) :type)
                                                    :typmod (getf (nth position result-targets) :typmod))
                                              (expr-collation (car item)) nil)
                                             (lift (car item) t))))
                        (cons expression (cdr item))))
                    order))))
        (values result-targets result-order (coerce calls 'list))))))

(defun same-group-column-p (left right)
  "Compare resolved columns by identity, ignoring incidental nullability."
  (when (and (eq (first left) :outer-ref) (eq (first right) :outer-ref))
    (return-from same-group-column-p
      (and (= (second left) (second right))
           (same-group-column-p (third left) (third right)))))
  (and (eq (first left) :col)
       (eq (first right) :col)
       (eq (getf (cddr left) :aggregate-output) (getf (cddr right) :aggregate-output))
       (= (second left) (second right))
       (eq (expr-type left) (expr-type right))
       (= (expr-typmod left) (expr-typmod right))
       (= (expr-collation left) (expr-collation right))
       (= (or (getf left :table-oid) 0)
          (or (getf right :table-oid) 0))
       (= (or (getf left :attnum) 0)
          (or (getf right :attnum) 0))))

(defun group-column-position (expr group-keys)
  (position expr group-keys :test #'same-group-column-p))

(defun selected-expression-equal-p (left right)
  ;; SQL99 target matching compares meaning, independent of transition slots.
  (cond ((equal left right) t)
        ((and (sql-jsonb-p left) (sql-jsonb-p right))
         (string= (sql-jsonb-output left) (sql-jsonb-output right)))
        ((and (sql-decimal-p left) (sql-decimal-p right))
         (and (= (sql-decimal-coefficient left) (sql-decimal-coefficient right))
              (= (sql-decimal-scale left) (sql-decimal-scale right))))
        ((and (sql-expression-key-p left) (sql-expression-key-p right))
         (equal (sql-expression-key-value left) (sql-expression-key-value right)))
        ((and (consp left) (consp right)
              (member (first left) '(:col :window-ref))
              (member (first right) '(:col :window-ref))
              (getf (cddr left) :window-key) (getf (cddr right) :window-key))
         (equal (sql-expression-key-value (getf (cddr left) :window-key))
                (sql-expression-key-value (getf (cddr right) :window-key))))
        ((and (consp left) (consp right)
              (eq (first left) :col) (eq (first right) :col)
              (getf (cddr left) :aggregate-key) (getf (cddr right) :aggregate-key))
         (equal (sql-expression-key-value (getf (cddr left) :aggregate-key))
                (sql-expression-key-value (getf (cddr right) :aggregate-key))))
        ((and (subquery-expression-p left) (subquery-expression-p right))
         (and (eq (expr-type left) (expr-type right))
              (eql (expr-typmod left) (expr-typmod right))
              (equal (subquery-semantic-key (second left))
                     (subquery-semantic-key (second right)))))
        ((and (consp left) (consp right))
         (or (same-group-column-p left right)
             (and (selected-expression-equal-p (car left) (car right))
                  (selected-expression-equal-p (cdr left) (cdr right)))))
        (t nil)))

(defun selected-target-equal-p (left right)
  "Keep semantic aggregate identity separate from internal output slot numbers."
  (selected-expression-equal-p
   (getf left :source-expr (getf left :expr))
   (getf right :source-expr (getf right :expr))))

(defun projected-target-ref (target position)
  "Reference one projected output slot with the target's SQL type metadata."
  (annotate-expression-collation
   (list :col position :type (getf target :type) :typmod (getf target :typmod))
   (expr-collation (getf target :expr)) nil))

(defun project-distinct-order (order targets)
  "Require selected ORDER BY expressions and use their output slots after grouping."
  (loop for (expression . direction) in order
        for position = (or (position expression targets :key (lambda (target) (getf target :expr)))
                           (position expression targets :key (lambda (target) (getf target :expr))
                                                        :test #'selected-expression-equal-p))
        unless position
          do (ereport "42P10" "for SELECT DISTINCT, ORDER BY expressions must appear in select list")
        collect (cons (projected-target-ref (nth position targets) (1+ position)) direction)))

;;; ---- evaluation ----
