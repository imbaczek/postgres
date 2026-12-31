;;;; Group keys, sort references and set-operation targets.

(in-package #:pg)

(defun same-group-key-p (left right)
  "Compare grouping expressions independently of transient subquery and whole-row metadata."
  (or (selected-expression-equal-p left right)
      (and (eq (first left) (first right))
           (some-local-plan-expression
            (lambda (node walk)
              (declare (ignore walk))
              (member (first node) '(:subplan :whole-row :tableoid)))
            left)
           (equal (subquery-semantic-key left) (subquery-semantic-key right)))))

(defun analyze-group-key-expression (raw scope)
  "Analyze a grouping expression, defaulting bare protocol parameters to text."
  (cond ((eq (first raw) :col) raw)
        ((and *query-parameter-types* (untyped-query-parameter-p raw))
         (resolve-deferred-query-parameter raw :text scope))
        (t (let ((*aggregate-disallowed-context* "GROUP BY"))
             (analyze-expr raw scope)))))

(defun resolve-group-key-target (ast scope target-provider target-expression)
  "Resolve SQL92 target references. A local input column takes precedence over an alias."
  (case (first ast)
    ((:numeric-literal :bool :bit-literal)
     (ereport "42601" "non-integer constant in GROUP BY"))
    (:const
     (let ((ordinal (second ast)))
       ;; C classifies the unsigned token before folding a leading minus.
       (unless (and (integerp ordinal) (<= (abs ordinal) +int4-max+))
         (ereport "42601" "non-integer constant in GROUP BY"))
       (let ((targets (funcall target-provider)))
         (unless (<= 1 ordinal (length targets))
           (ereport "42P10" "GROUP BY position ~d is not in select list" ordinal))
         (nth (1- ordinal) targets))))
    (:column
     (when (and (not (third ast))
                (not (and (string= (second ast) "tableoid")
                          (some (lambda (relation) (select-tableoid relation scope))
                                (select-scope-system-column-relations scope))))
                (not (find (second ast) (select-scope-columns scope)
                           :key #'select-column-name :test #'string=)))
       (let* ((name (second ast))
              (matches (remove-if-not (lambda (target)
                                        (equal name (or (getf target :alias) (getf target :name)
                                                        (target-default-name (getf target :expr)))))
                                      (funcall target-provider)))
              (first (first matches)))
         (when (rest matches)
           (let ((expression (funcall target-expression first)))
             (dolist (target (rest matches))
               (unless (same-group-key-p expression (funcall target-expression target))
                 (ereport "42702" "GROUP BY ~s is ambiguous" name)))))
         first)))))

(defun check-selected-group-key (expression)
  "Reject aggregates and windows owned by this query in a selected grouping key."
  (flet ((reject-aggregate ()
           (ereport "42803" "aggregate functions are not allowed in GROUP BY")))
    (some-local-plan-expression
     (lambda (form walk)
       (case (first form)
         (:col
          (when (getf (cddr form) :aggregate-output) (reject-aggregate)))
         (:window-ref
          (ereport "42P20" "window functions are not allowed in GROUP BY"))
         (:outer-ref (values nil t))
         (:subplan
          (let ((descriptor (second form)))
            (visit-prepared-query-expressions
             (lambda (part level)
               (when (and (eq (first part) :outer-ref) (= (second part) level)
                          (eq (first (third part)) :col)
                          (getf (cddr (third part)) :aggregate-output))
                 (reject-aggregate)))
             (sql-subplan-prepared descriptor) 1)
            (values (funcall walk (sql-subplan-test descriptor)) t)))))
     expression)))

(defun require-sort-group-collation (expression &optional defer-projected-p)
  "Reject a sort or grouping key whose collatable inputs disagree."
  (when (and (not (and defer-projected-p (member (first expression) '(:col :outer-ref))))
             (plusp (sql-type-collation-oid (expr-type expression)))
             (zerop (expr-collation expression)))
    (ereport "42P21" "collation mismatch between implicit collations"
             :hint "You can choose the collation by applying the COLLATE clause to one or both expressions."))
  expression)

(defun resolve-collated-arm-target (target scope)
  "Type a collated set-arm output when its own ORDER BY or GROUP BY selects it."
  (let* ((expression (getf target :expr))
         (occurrence (when (eq (first expression) :const)
                       (getf (cddr expression) :pending-collated-arm-occurrence))))
    (when occurrence
      (let ((resolved (resolve-deferred-query-parameter occurrence :text scope)))
        (multiple-value-bind (oid explicit-p) (expr-collation occurrence)
          (annotate-expression-collation resolved oid explicit-p))
        (setf (getf (cddr occurrence) :type) :text
              (getf target :expr) resolved)))))

(defun analyze-group-keys (group-asts scope &optional targets analyzed-targets unresolved order)
  "Resolve grouping keys after earlier clauses have assigned parameter types."
  (let ((keys nil) (expanded-targets nil))
    (labels ((select-targets ()
               (or analyzed-targets expanded-targets
                   (setf expanded-targets (expand-select-targets targets scope))))
             (target-expression (target)
               (if analyzed-targets
                   (getf target :expr)
                   (analyze-group-key-expression (getf target :expr) scope)))
             (target-key (target)
               (let ((expression (or (when analyzed-targets (resolve-collated-arm-target target scope))
                                     (target-expression target))))
                 (when analyzed-targets
                   (check-selected-group-key expression)
                   (let ((raw (cdr (assoc target unresolved))))
                     (when raw
                       (setf expression (resolve-deferred-query-parameter raw :text scope)
                             (getf target :expr) expression))))
                 expression)))
      (dolist (ast group-asts)
        (let* ((target (resolve-group-key-target ast scope #'select-targets #'target-expression))
               (expr (if target (target-key target)
                         (let ((key (analyze-group-key-expression ast scope)))
                           (or (car (find key order :key #'car :test #'same-group-key-p))
                               key)))))
          (require-sql-equality-operator (expr-type expr))
          (when (analyzed-expression-contains-set-p expr)
            (ereport "0A000" "set-returning functions are not supported in GROUP BY"))
          (require-sort-group-collation expr t)
          (unless (member expr keys :test #'same-group-key-p)
            (push expr keys)))))
    (nreverse keys)))

(defun resolve-order-target-position (position targets)
  "Resolve a deferred output parameter when ORDER BY needs its comparison type."
  (when *query-parameter-types*
    (let* ((target (nth position targets))
           (expression (or (resolve-collated-arm-target target nil) (getf target :expr)))
           (parameter (or (pending-common-type-parameter expression)
                          (and (untyped-query-parameter-p expression) expression))))
      (when parameter
        (let ((resolved (resolve-deferred-query-parameter parameter :text nil)))
          (when (eq parameter expression)
            (multiple-value-bind (oid explicit-p) (expr-collation expression)
              (annotate-expression-collation resolved oid explicit-p)))
          (setf (getf target :expr) resolved))
        (setf (getf target :type) :text
              (getf target :typmod) -1))))
  (values position t))

(defun selected-order-target-position (item targets &optional (clause "ORDER BY"))
  "Resolve SQL92 ordinals and aliases; otherwise let the caller analyze expressions."
  (let* ((raw (getf item :expr))
         (aliases (when (and (eq (first raw) :column) (null (third raw)))
                    (remove-if-not (lambda (target) (string= (second raw) (getf target :name)))
                                   targets))))
    (when (and (eq (first raw) :const) (integerp (second raw))
               (<= (abs (second raw)) +int4-max+))
      (unless (<= 1 (second raw) (length targets))
        (if (string= clause "ORDER BY")
            (ereport "42P10" "ORDER BY position is not in select list")
            (ereport "42P10" "~a position ~d is not in select list" clause (second raw))))
      (return-from selected-order-target-position (resolve-order-target-position (1- (second raw)) targets)))
    (when (member (first raw) '(:const :bool :numeric-literal :bit-literal))
      (ereport "42601" "non-integer constant in ~a" clause))
    (when aliases
      (unless (every (lambda (target) (selected-target-equal-p (first aliases) target))
                     (rest aliases))
        (ereport "42702" "~a \"~a\" is ambiguous" clause (second raw)))
      (return-from selected-order-target-position
        (resolve-order-target-position (position (first aliases) targets :test #'eq) targets)))
    ;; A bare unknown parameter is already represented by its projection
    ;; target. Reuse it before asking the expression analyzer for its type.
    (when (and *query-parameter-types* (untyped-query-parameter-p raw))
      (let ((position
              (position-if (lambda (target)
                             (let ((expression (getf target :expr)))
                               (let ((parameter (if (eq (first expression) :parameter)
                                                    expression
                                                    (pending-common-type-parameter expression))))
                                 (and parameter (eql (second parameter) (second raw))))))
                           targets)))
        (when position
          (return-from selected-order-target-position (resolve-order-target-position position targets)))))
    (values nil nil)))

(defun distinct-on-expression-equal-p (left right)
  "Match DISTINCT ON expressions without losing an explicit COLLATE."
  (multiple-value-bind (left-oid left-explicit-p) (expr-collation left)
    (multiple-value-bind (right-oid right-explicit-p) (expr-collation right)
      (and (eql left-oid right-oid)
           (eq left-explicit-p right-explicit-p)
           (or (and (eq (first left) :const) (eq (first right) :const)
                    (eq (expr-type left) (expr-type right))
                    (eql (expr-typmod left) (expr-typmod right))
                    (selected-expression-equal-p (second left) (second right)))
               (selected-expression-equal-p left right))))))

(defun analyzed-order-direction (item)
  "Keep default ordering compact and mark explicit nondefault NULL placement."
  (let ((descending-p (getf item :desc)))
    (case (getf item :nulls)
      (:first (if descending-p t :asc-nulls-first))
      (:last (when descending-p :desc-nulls-last))
      (otherwise descending-p))))

(defun union-input-expression (target slot type typmod)
  "Coerce projected arm values; resolve unknown constants during analysis."
  (let ((expression (getf target :expr))
        (source (getf target :type)))
    (cond
      ((in-unknown-constant-p expression)
       (bind-persistent-constant
        (view-constant-source expression)
        (list :const (sql-cast-value (second expression) :text type -1)
              :type type :typmod -1 :explicit-cast t)))
      ((eq source type) (list :col slot :type type :typmod typmod))
      ((and (member source '(:text :varchar)) (member type '(:text :varchar)))
       (list :join-relabel (list :col slot :type source :typmod (getf target :typmod))
             :type type :typmod -1))
      (t (list :cast (list :col slot :type source :typmod (getf target :typmod))
               :type type :typmod -1)))))

(defun set-operation-collation-input (target)
  "Use the column collation where a VALUES node already merged its rows."
  (let ((oid (getf target :collation-oid)))
    (if oid
        (list :col 0 :type (getf target :type) :collation-oid oid :explicit-collation-p nil)
        (getf target :expr))))

(defun sql-set-operation-name (operation)
  (case operation
    ((:intersect :intersect-all) "INTERSECT")
    ((:except :except-all) "EXCEPT")
    (otherwise "UNION")))

(defun analyze-union-targets (left right &optional set-operation)
  (unless (= (length left) (length right))
    (ereport "42601" "each ~a query must have the same number of columns"
             (sql-set-operation-name set-operation)))
  (let ((targets nil) (left-input nil) (right-input nil))
    (loop for ltarget in left for rtarget in right for slot from 1
          do (multiple-value-bind (type typmod) (union-common-type ltarget rtarget (sql-set-operation-name set-operation))
               (dolist (target (list ltarget rtarget))
                 (let ((parameter (pending-common-type-parameter (getf target :expr))))
                   (when parameter
                     (setf (getf target :expr) (resolve-deferred-query-parameter parameter type nil)
                           (getf target :type) type
                           (getf target :typmod) -1))))
               (let ((output (list :col slot :type type :typmod typmod))
                     (left-coercion (union-input-expression ltarget slot type typmod))
                     (right-coercion (union-input-expression rtarget slot type typmod)))
                 (when (and set-operation (plusp (sql-type-collation-oid type)))
                   (let* ((inputs
                            (loop for target in (list ltarget rtarget)
                                  for coercion in (list left-coercion right-coercion)
                                  for expression = (set-operation-collation-input target)
                                  collect (cond
                                            ((and (in-unknown-constant-p expression)
                                                  (not (nth-value 1 (expr-collation expression))))
                                             coercion)
                                            ;; A type-changing coercion of an uncollated Var
                                            ;; contributes the result type's default collation.
                                            ((and (not (eq (expr-type expression) type))
                                                  (member (first expression) '(:col :outer-ref))
                                                  (zerop (expr-collation expression)))
                                             coercion)
                                            (t expression))))
                          ;; A projected column with no collation contributes no
                          ;; preference. A conflict formed in this query still does.
                          (oid (merge-expression-collations inputs)))
                     (when (and (eql oid 0) (not (eq set-operation :union-all)))
                       (ereport "42P21" "could not determine common collation for ~a"
                                (sql-set-operation-name set-operation)))
                     (annotate-expression-collation output (or oid 0) nil)))
                 (push (list :name (getf ltarget :name) :type type :typmod typmod
                             :table-oid 0 :attnum 0 :expr output)
                       targets)
                 (push left-coercion left-input)
                 (push right-coercion right-input))))
    (values (nreverse targets) (list (nreverse left-input) (nreverse right-input)))))

(defun analyze-union-order (order targets)
  (mapcar
   (lambda (item)
     (multiple-value-bind (position selected-p) (selected-order-target-position item targets)
       (unless selected-p
         (let ((raw (getf item :expr)))
           (when (eq (first raw) :column)
             (if (third raw)
                 (ereport "42P01" "missing FROM-clause entry for table ~a" (second raw))
                 (ereport "42703" "column ~a does not exist" (second raw))))
           (ereport "0A000" "invalid UNION/INTERSECT/EXCEPT ORDER BY clause"
                    :detail "Only result column names can be used, not expressions or functions."
                    :hint "Add the expression/function to every SELECT, or move the UNION into a FROM clause.")))
       (require-sql-ordering-operator (getf (nth position targets) :type))
       (cons (getf (nth position targets) :expr) (analyzed-order-direction item))))
   order))
