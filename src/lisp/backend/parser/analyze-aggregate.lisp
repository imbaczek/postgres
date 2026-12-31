;;;; Aggregate and window call binding, input scopes, grouping and output references.

(in-package #:pg)

(defvar *select-aggregate-analysis* nil)

(defvar *aggregate-order-mode* nil)

(defun aggregate-output-ref (position type)
  "Reference the internal row produced by an aggregate plan."
  (list :col position :type type :typmod -1
        :table-oid 0 :attnum position))

(defun aggregate-row-independent-expression-p (expr)
  "True when an analyzed expression does not depend on an input row."
  (not (expression-contains-column-p expr)))

(defun analyze-string-aggregate-input (raw scope &optional analyzed-arguments unresolved before-lookup selected)
  "Resolve both string_agg arguments together and keep them paired for planning."
  (let ((*inside-aggregate-input-p* t))
    (multiple-value-bind (arguments names deferred)
        (if analyzed-arguments
            (values analyzed-arguments nil
                    (mapcar (lambda (input pending) (and pending input)) (third raw) unresolved))
            (analyze-catalog-call-inputs (third raw) scope :defer-untyped-p t
                                                           :before-named-validation before-lookup))
      (declare (ignore names))
      (let* ((preferred (if (find :bytea arguments :key #'expr-type) :bytea :text))
             (candidates (when (native-call-namespace-overrides-p)
                           (visible-native-aggregate-window-candidates raw "string_agg" 2)))
             (type (cond
                     (selected (first (scalar-builtin-argument-types selected)))
                     ((or (null candidates)
                          (find preferred candidates
                                :key (lambda (descriptor) (first (scalar-builtin-argument-types descriptor)))))
                      preferred)
                     (t (first (scalar-builtin-argument-types (first candidates)))))))
        (unless (and (= (length arguments) 2)
                     (loop for arg in arguments for pending in deferred
                           always (or pending (in-unknown-constant-p arg)
                                      (sql-implicit-coercion-p (expr-type arg) type))))
          (ereport "42883" "function string_agg(~a) does not exist" (call-signature arguments)))
        (let* ((originals (loop for arg in arguments for pending in deferred
                                collect (if pending (resolve-deferred-query-parameter pending type scope) arg)))
               (inputs (mapcar (lambda (arg) (coerce-common-expression arg type)) originals)))
          (values (list :array inputs :type (sql-array-type type) :typmod -1 :multidims nil)
                  type originals))))))

(defun relocated-numeric-aggregate-transition (raw kind argument unknown-p)
  "Select an admitted transition after filtering out moved overloads."
  (when (and (member kind '(:sum :avg :min :max))
             (native-call-namespace-overrides-p))
    (let* ((name (second raw))
           (candidates (visible-native-aggregate-window-candidates raw name 1)))
      (cond (unknown-p
             (when (/= (length candidates) (length (aggregate-call-candidates name 1)))
               (resolve-scalar-builtin name candidates
                                       (list (or argument (list :const +null+ :type :text))))))
            (t (or (find (aggregate-window-input-signature kind argument) candidates
                         :test #'equal :key #'scalar-builtin-canonical-signature)
                   (resolve-scalar-builtin name candidates (list argument))))))))

(defun analyze-aggregate-input (raw scope kind &optional analyzed-arguments unresolved window-p before-lookup selected)
  "Resolve supported pg_aggregate signatures before transition setup."
  (when (and (not (and window-p analyzed-arguments))
             (find :named-arg (third raw) :key (lambda (argument) (and (consp argument) (first argument)))))
    (ereport "0A000" "aggregates cannot use named arguments"))
  (when (eq kind :count)
    (when before-lookup (funcall before-lookup))
    (unless (or (eq (first raw) :count-star) (getf (cdddr raw) :call-star))
      (ereport "42809" "~@[~a.~]~a(*) must be used to call a parameterless aggregate function"
               (getf (cdddr raw) :schema) (second raw)))
    (return-from analyze-aggregate-input (values nil :int8)))
  (when (eq kind :string-agg)
    (return-from analyze-aggregate-input
      (analyze-string-aggregate-input raw scope analyzed-arguments unresolved before-lookup selected)))
  (unless (= 1 (length (third raw)))
    (let ((arguments
            (if analyzed-arguments
                (progn
                  (when before-lookup (funcall before-lookup))
                  analyzed-arguments)
                (analyze-catalog-call-inputs
                 (third raw) scope :defer-untyped-p t :before-named-validation before-lookup))))
      (ereport "42883" "function ~@[~a.~]~a(~a) does not exist"
               (getf (cdddr raw) :schema) (second raw) (call-signature arguments))))
  (let* ((*inside-aggregate-input-p* t)
         (input (first (third raw)))
         (untyped-p (or (first unresolved)
                        (and (null selected) *query-parameter-types* (untyped-query-parameter-occurrence-p input))))
         ;; Keep an unknown input available for overload selection without
         ;; asking ANALYZE-EXPR to resolve an untyped parameter prematurely.
         (argument (cond ((and untyped-p (eq kind :count-expr))
                          (analyze-type-neutral-expression input scope (first unresolved)))
                         (untyped-p (resolve-deferred-parameter-collation input) nil)
                         (analyzed-arguments (first analyzed-arguments))
                         (t (analyze-expr input scope))))
         (unknown-p (progn (when before-lookup (funcall before-lookup))
                           (or untyped-p (in-unknown-constant-p argument))))
         (transition (when (member kind '(:min :max :sum :avg))
                       (or selected (relocated-numeric-aggregate-transition raw kind argument unknown-p))))
         (original argument)
         (argument
           (cond ((and transition
                       (or unknown-p
                           (not (equal (aggregate-window-input-signature kind argument)
                                       (scalar-builtin-canonical-signature transition)))))
                  (let ((type (first (scalar-builtin-argument-types transition))))
                    (if untyped-p
                        (resolve-deferred-query-parameter input type scope)
                        (coerce-scalar-builtin-argument argument type))))
                 ((and unknown-p (member kind '(:min :max)))
                  (if untyped-p
                      (resolve-deferred-query-parameter input :text scope)
                      (coerce-common-expression argument :text)))
                 ((and unknown-p (eq kind :array-agg) (native-call-namespace-overrides-p)
                       (= 1 (length (visible-native-aggregate-window-candidates raw "array_agg" 1))))
                  (ereport "42804" "could not determine polymorphic type because input has type unknown"))
                 ((and unknown-p (member kind '(:sum :avg :array-agg)))
                  (ereport "42725" "function ~a(unknown) is not unique" (second raw)))
                 ((and untyped-p (eq kind :json-agg))
                  (ereport "42804" "could not determine polymorphic type because input has type unknown"))
                 (t argument)))
         (type (expr-type argument)))
    (ecase kind
      (:count-expr (values argument :int8))
      ((:min :max :sum :avg)
       (let* ((name (second raw))
              (descriptor (or transition
                              (find-native-aggregate-window-descriptor
                               (aggregate-window-call-name kind)
                               (aggregate-window-input-signature kind argument)))))
         (unless descriptor
           (ereport "42883" "function ~a(~a) does not exist" name (typed-arg-name argument)))
         (values argument (scalar-builtin-result-type descriptor)
                 (when (and transition original (not (eq argument original)))
                   (list original)))))
      (:json-agg
       (check-json-conversion-input argument)
       (values argument :json))
      (:array-agg
       (let ((array-type (if (array-aggregate-element-type type) type (sql-array-type type))))
         (unless array-type
           (ereport "0A000" "array_agg does not support input type ~a" (typed-arg-name argument)))
         (values argument array-type))))))

(defun aggregate-order-argument-position (expression slots originals)
  "Match SQL99 sort keys against arguments without their implicit casts.
An unknown literal is converted in place by C; compare its typed value."
  (loop for slot in slots
        for position from 0
        for original = (nth position originals)
        when (cond
               ((null original) (selected-expression-equal-p expression slot))
               ((in-unknown-constant-p original)
                (and (eq (first expression) :const)
                     (not (in-unknown-constant-p expression))
                     (eq (expr-type expression) (expr-type slot))
                     (eql (expr-typmod expression) (expr-typmod slot))
                     (if (eq (expr-type slot) :bytea)
                         (equalp (second expression) (second slot))
                         (equal (second expression) (second slot)))
                     (= (expr-collation expression) (expr-collation slot))
                     (eq (nth-value 1 (expr-collation expression))
                         (nth-value 1 (expr-collation slot)))))
               (t (selected-expression-equal-p expression original)))
          return position))

(defun analyze-aggregate-sort (raw scope kind input originals)
  "Build sort slots and mark transitions that can pass a single datum directly."
  (let* ((options (cdddr raw))
         (distinct-p (getf options :call-distinct))
         (ordered-set-p (or (member kind '(:mode :percentile-disc :percentile-cont))
                            (hypothetical-aggregate-kind-p kind)))
         (order (getf options (if ordered-set-p :call-within-group :call-order)))
         (arguments (cond (ordered-set-p originals)
                          ((eq kind :string-agg) (second input))
                          (input (list input))))
         (slots (copy-list arguments))
         (keys nil)
         (*inside-aggregate-input-p* t))
    (labels ((sort-type (expression)
               ;; PostgreSQL supplies text when the sort or DISTINCT uses
               ;; this exact unknown occurrence as a key.
               (when (and (eq (first expression) :parameter)
                          (eq (expr-type expression) :unknown))
                 (resolve-deferred-query-parameter expression :text scope)
                 (setf (getf (cddr expression) :type) :text))
               (expr-type (require-sort-group-collation expression t)))
             (key (position type direction expression &optional explicit-p)
               (unless (assoc position keys)
                 (unless explicit-p (require-sql-ordering-operator type))
                 (let* ((oid (expr-collation expression))
                        (entry (list position type direction)))
                   (push (if (= oid (sql-type-collation-oid type))
                             entry
                             (nconc entry (list oid)))
                         keys))))
             (direction (item)
               (let ((using (getf item :using)))
                 (if using
                     (let ((descending (member using '((">") ("pg_catalog" ">")) :test #'equal)))
                       (unless (or descending (member using '(("<") ("pg_catalog" "<")) :test #'equal))
                         (if (and (or (null (cdr using))
                                      (and (null (cddr using)) (string= (first using) "pg_catalog")))
                                  (member (car (last using)) '("=" "<>" "!=" "<=" ">=") :test #'string=))
                             (ereport "42809" "operator ~a is not a valid ordering operator" (car (last using)))
                             (ereport "0A000" "unsupported aggregate ordering operator")))
                       (analyzed-order-direction (list :desc (not (null descending))
                                                       :nulls (getf item :nulls))))
                     (analyzed-order-direction item)))))
      (loop for item in order for sort-position from 0
            do
               (let* ((expression (if ordered-set-p (nth sort-position arguments)
                                      (analyze-type-neutral-expression (getf item :expr) scope)))
                      (position (if ordered-set-p sort-position
                                    (aggregate-order-argument-position expression slots originals)))
                      (type (sort-type (if position (nth position slots) expression))))
                 (when (and position (eq (first expression) :parameter)
                            (eq (expr-type expression) :unknown))
                   ;; The sort reference was replaced with the argument occurrence.
                   (setf (getf (cddr expression) :type) type))
                 (when (or (not (getf item :using)) (member type '(:json :json-array)))
                   (require-sql-ordering-operator type))
                 (unless position
                   (when distinct-p
                     (ereport "42P10" "in an aggregate with DISTINCT, ORDER BY expressions must appear in argument list"))
                   (setf position (length slots)
                         slots (append slots (list expression))))
                 (let ((direction (direction item)))
                   (when (and (getf item :using) (member type '(:xid :cstring)))
                     (let ((name (string-downcase (symbol-name type))))
                       (ereport "42883" "operator does not exist: ~a ~a ~a"
                                name (car (last (getf item :using))) name)))
                   (key position type direction (nth position slots) (getf item :using)))))
      (when distinct-p
        (loop for argument in arguments for position from 0
              do (key position (sort-type argument) nil argument))))
    (list* :keys (nreverse keys)
           :order-inputs (nthcdr (if ordered-set-p 1 (length arguments)) slots)
           :distinct-width (and distinct-p (length arguments))
           (when (and arguments (not (eq kind :string-agg)) (null (rest slots)))
             (list :scalar-input-p t)))))

(defun aggregate-collation-inputs (kind input)
  "Unpack the value and delimiter stored together by string_agg."
  (case kind
    (:string-agg (second input))
    ((:lead :lag :first-value :last-value :nth-value) input)
    (otherwise (list input))))

(defun local-window-reference-p (expression)
  "Recognize a window operand owned by this query level."
  (and *select-window-functions* (plusp (length *select-window-functions*))
       (some-local-plan-expression
        (lambda (form walk)
          (declare (ignore walk))
          (eq (first form) :window-ref))
        expression)))

(defun check-aggregate-cte-depth (owner-depth cte-depth cte-name)
  "Reject references that cannot follow a lifted aggregate to its owning query."
  (when (and cte-depth (< cte-depth owner-depth))
    (ereport "0A000" "outer-level aggregate cannot use a nested CTE"
             :detail (format nil "CTE ~s is below the aggregate's semantic level." cte-name))))

(defun validate-ordered-set-direct-scope (direct-args depth)
  "Check direct arguments without letting them determine aggregate ownership."
  (dolist (argument direct-args)
    (when (analyzed-expression-contains-set-p argument)
      (ereport "0A000" "aggregate function calls cannot contain set-returning function calls"
               :hint "You might be able to move the set-returning function into a LATERAL FROM item."))
    (when (local-window-reference-p argument)
      (ereport "42803" "aggregate function calls cannot contain window function calls"))
    (multiple-value-bind (owner nested variable cte-depth cte-name) (aggregate-input-owner-depth argument)
      (declare (ignore owner))
      (when (and variable (< variable depth))
        (ereport "42803" "outer-level aggregate cannot contain a lower-level variable in its direct arguments"))
      (when (and nested (<= nested depth))
        (ereport "42803" "aggregate function calls cannot be nested"))
      (check-aggregate-cte-depth depth cte-depth cte-name))))

(defun ordered-set-result-type (kind input direct-args)
  "Use the sort operand's type, with the corresponding array type for multiple fractions."
  (when (hypothetical-aggregate-kind-p kind)
    (return-from ordered-set-result-type
      (if (member kind '(:hypothetical-rank :hypothetical-dense-rank)) :int8 :float8)))
  (let ((type (expr-type input)))
    (if (eq (expr-type (first direct-args)) :float8-array)
        (or (sql-array-type type)
            (ereport "42704" "could not find array type for data type ~a" (sql-type-display-name type)))
        type)))

(defun check-aggregate-call-owner (owner input sort depth nested-depth arguments-preanalyzed)
  "Check nesting and placement after determining the aggregate's semantic owner."
  (when (or (local-window-reference-p input)
            (some #'local-window-reference-p (getf sort :order-inputs)))
    (ereport "42803" "aggregate function calls cannot contain window function calls"))
  (cond
    ((and owner (not (member (getf owner :kind) '(:select-target :order-by :having :window))))
     (ereport "42803" "aggregate functions are not allowed in ~a"
              (case (getf owner :kind)
                (:filter "FILTER")
                (:group-by "GROUP BY")
                (:window-frame-range "window RANGE")
                (t "this expression"))))
    ((and (null owner) *aggregate-disallowed-context*)
     (ereport "42803" "aggregate functions are not allowed in ~a" *aggregate-disallowed-context*)))
  (when (or (and owner (getf owner :inside-input))
            (and arguments-preanalyzed (eql nested-depth depth)))
    (ereport "42803" "aggregate function calls cannot be nested")))

(defun analyze-aggregate-call (raw scope &optional analyzed-arguments unresolved analyzed-filter ordered-set-kind direct-args selected)
  ;; Semantic ownership follows referenced levels, not merely the syntactic query.
  (unless *select-aggregate-analysis*
    (ereport "42803" "aggregate functions are not allowed in ~a"
             (or *aggregate-disallowed-context*
                 (when *analyzing-call-arguments-p* "CALL arguments")
                 "this expression")))
  (when (and (null *select-analysis-frame*) *inside-aggregate-input-p*)
    (ereport "42803" "aggregate function calls cannot be nested"))
  (when (getf (cdddr raw) :null-treatment)
    (ereport "42809" "aggregate functions do not accept RESPECT/IGNORE NULLS"))
  (let ((kind (or ordered-set-kind
                  (when selected (aggregate-call-kind-for-name (scalar-builtin-name selected) (third raw) nil))
                  (raw-aggregate-kind raw)))
        (frame *select-analysis-frame*)
        (filter analyzed-filter)
        (inside-input-p *inside-aggregate-input-p*))
    (when analyzed-arguments
      (dolist (argument analyzed-arguments)
        (some-local-plan-expression
         (lambda (form walk)
           (declare (ignore walk))
           (when (eq (first form) :set-func)
             (ereport "0A000" "set-returning functions are not allowed in this expression")))
         argument)))
    (multiple-value-bind (input type sort)
        (let ((old-inside-input (and frame (getf frame :inside-input))))
          (with-select-frame-property (frame :inside-input t)
            (multiple-value-bind (argument result-type originals)
                (if ordered-set-kind
                    (let ((input (first analyzed-arguments)))
                      (values input (ordered-set-result-type kind input direct-args) analyzed-arguments))
                    (analyze-aggregate-input
                     raw scope kind analyzed-arguments unresolved nil
                     (when (and (null filter) (getf (cdddr raw) :call-filter))
                       (lambda ()
                         (let ((*inside-aggregate-input-p* inside-input-p))
                           (with-select-frame-property (frame :inside-input old-inside-input)
                             (setf filter (analyze-aggregate-filter raw scope))))))
                     selected))
              (values argument result-type
                      (when (or ordered-set-kind (getf (cdddr raw) :call-order) (getf (cdddr raw) :call-distinct))
                        (analyze-aggregate-sort raw scope kind argument originals))))))
      (multiple-value-bind (depth nested-depth variable cte-depth cte-name)
          (aggregate-input-owner-depth
           (if (or filter sort)
               (list :array (append (list input) (getf sort :order-inputs) (when filter (list filter))))
               input))
        (declare (ignore variable))
        (let* ((native-oid (record-aggregate-window-call raw kind input direct-args
                                                         (when selected (native-implementation-oid selected))))
               (owner (loop with current = frame repeat depth
                            do (setf current (getf current :parent))
                            finally (return current)))
               (analysis (or owner *select-aggregate-analysis*)))
          (check-aggregate-call-owner owner input sort depth nested-depth analyzed-arguments)
          (check-aggregate-cte-depth depth cte-depth cte-name)
          (when direct-args (validate-ordered-set-direct-scope direct-args depth))
          (when (plusp depth)
            (setf input (rebase-aggregate-input input depth)
                  direct-args (mapcar (lambda (argument) (rebase-aggregate-input argument depth)) direct-args))
            (when filter (setf filter (rebase-aggregate-input filter depth)))
            (when sort
              (setf (getf sort :order-inputs)
                    (mapcar (lambda (expression) (rebase-aggregate-input expression depth))
                            (getf sort :order-inputs)))))
          (let* ((descriptors (getf analysis :descriptors))
                 (direct-key (when direct-args (subquery-semantic-key direct-args)))
                 (existing
                   (when (or (eq *aggregate-order-mode* :existing-only)
                             (and (not (analyzed-expression-volatile-p input))
                                  (not (analyzed-expression-volatile-p filter))
                                  (notany #'analyzed-expression-volatile-p direct-args)
                                  (notany #'analyzed-expression-volatile-p (getf sort :order-inputs))))
                     (position-if (lambda (descriptor)
                                    (and (eql native-oid (getf descriptor :native-oid))
                                         (selected-expression-equal-p input (getf descriptor :input))
                                         (selected-expression-equal-p filter (getf descriptor :aggregate-filter))
                                         (let ((previous (getf descriptor :direct-args)))
                                           (if direct-key (equal direct-key (subquery-semantic-key previous))
                                               (null previous)))
                                         (equal (subquery-semantic-key sort)
                                                (subquery-semantic-key (getf descriptor :aggregate-sort)))))
                                  descriptors)))
                 (index (or existing (length descriptors))))
            (when (and (eq *aggregate-order-mode* :existing-only) (null existing))
              (ereport "42803" "aggregate is not present in the SELECT list"))
            (unless existing
              (vector-push-extend (list* :kind kind :input input :type type :source-expr raw
                                         :aggregate-sort sort :aggregate-filter filter :native-oid native-oid
                                         (when direct-args (list :direct-args direct-args)))
                                  descriptors))
            (let ((reference (append (aggregate-output-ref
                                      (+ (length (getf analysis :group-keys)) index 1) type)
                                     (list :aggregate-output t
                                           :aggregate-key
                                           (make-sql-expression-key
                                            :value (list* :aggregate kind type
                                                          (if sort (list* :ordered-input (subquery-semantic-key input)
                                                                          (subquery-semantic-key sort)
                                                                          (when direct-key (list direct-key)))
                                                              (subquery-semantic-key input))
                                                          (when filter (list (subquery-semantic-key filter)))))))))
              (inherit-expression-collation
               reference (aggregate-collation-inputs kind input))
              (when (getf analysis :group-layout-pending)
                (setf (getf (cddr reference) :aggregate-layout-pending) t)
                (push reference (getf analysis :pending-aggregate-refs)))
              (if (zerop depth) reference
                  (list :outer-ref depth reference :type type :typmod -1)))))))))

(defun install-aggregate-group-layout (analysis group-keys)
  "Place transition outputs after the group keys once the group width is known."
  (let ((width (length group-keys)))
    (dolist (reference (getf analysis :pending-aggregate-refs))
      (let ((position (+ width (second reference))))
        (setf (second reference) position
              (getf (cddr reference) :attnum) position)
        (remf (cddr reference) :aggregate-layout-pending)))
    (setf (getf analysis :group-keys) group-keys
          (getf analysis :pending-aggregate-refs) nil
          (getf analysis :group-layout-pending) nil))
  group-keys)

(defun aggregate-expression-signature (form descriptors)
  "Compare semantic aggregate identities independently of their result slots."
  (cond
    ((atom form) form)
    ((eq (first form) :outer-ref) form)
    ((and (eq (first form) :col) (getf (cddr form) :aggregate-output))
     (let* ((offset (length (getf *select-aggregate-analysis* :group-keys)))
            (descriptor (aref descriptors (- (second form) offset 1))))
       (list :aggregate (getf descriptor :kind) (getf descriptor :input)
             (getf descriptor :aggregate-sort) (getf descriptor :aggregate-filter)
             (getf descriptor :direct-args))))
    (t (map-local-expression-operands
        (lambda (operand) (aggregate-expression-signature operand descriptors)) form))))

(defun aggregate-input-column-name (expression scope)
  (if (typep scope 'select-scope)
      (let ((column
              (find expression
                    (append (select-scope-columns scope)
                            (mapcan #'select-relation-columns (select-scope-relations scope)))
                    :key #'select-column-expr :test #'same-group-column-p)))
        (and column (select-column-name column)))
      (when scope
        (pg-column-name (aref (pg-class-columns scope) (1- (second expression)))))))

(defun rewrite-aggregate-columns (form group-keys &optional scope direct-argument-p)
  "Rebase grouped input Vars while leaving lifted aggregate result slots intact."
  (cond
    ((atom form) form)
    ((member (first form) '(:outer-ref :window-ref)) form)
    ((member (first form) '(:subplan :whole-row :tableoid))
     (let ((position (position form group-keys :test #'same-group-key-p)))
       (cond (position
              (inherit-expression-collation
               (aggregate-output-ref (1+ position) (expr-type form)) (list form)))
             ((eq (first form) :subplan)
              (rewrite-subplan-group-columns form group-keys scope))
             ((eq (first form) :tableoid)
              (ereport "42803"
                       "column \"tableoid\" must appear in the GROUP BY clause or be used in an aggregate function"))
             (t (ereport "42803"
                         "whole-row reference must appear in the GROUP BY clause or be used in an aggregate function")))))
    ((eq (first form) :col)
     (if (getf (cddr form) :aggregate-output)
         form
         (let ((position (group-column-position form group-keys)))
           (unless position
             (ereport "42803"
                      "column \"~a\" must appear in the GROUP BY clause or be used in an aggregate function"
                      (or (aggregate-input-column-name form scope) "?column?")
                      :detail (when direct-argument-p
                                "Direct arguments of an ordered-set aggregate must use only grouped columns.")))
           (inherit-expression-collation
            (aggregate-output-ref (1+ position) (expr-type form)) (list form)))))
    (t
     (let ((position (position form group-keys :test #'same-group-key-p)))
       (if position
           (inherit-expression-collation
            (aggregate-output-ref (1+ position) (expr-type form)) (list form))
           (map-local-expression-operands
            (lambda (operand) (rewrite-aggregate-columns operand group-keys scope direct-argument-p)) form))))))

(defun deferred-output-parameter-expression (raw parameter mode scope)
  "Keep a provisional output expression until its query boundary chooses a type."
  (let* ((occurrence
           (when (and (eq mode :set-arm) (eq (first raw) :collate))
             (analyze-type-neutral-expression raw scope)))
         (collation (if occurrence (expr-collation occurrence)
                        (resolve-deferred-parameter-collation raw))))
    (annotate-expression-collation
     (cond ((eq mode :text)
            (list :parameter (second parameter) :type :text :typmod -1))
           (occurrence
            ;; C coerces a temporary CollateExpr for set output type and
            ;; collation selection, but leaves the arm's parameter unknown.
            (list :const +null+ :type :text :typmod -1
                  :pending-collated-arm-occurrence occurrence))
           (t (list :const +null+ :type :text :typmod -1 :pending-common-type-parameter raw)))
     collation t)))

(defun analyze-aggregate-targets (raw-targets scope group-keys &optional unknown-output-mode)
  "Analyze targets with query-owned descriptors, or a fresh standalone aggregate context."
  (let* ((*select-aggregate-analysis*
           (or *select-aggregate-analysis*
               (list :group-keys group-keys
                     :descriptors (make-array 0 :adjustable t :fill-pointer 0))))
         (descriptors (getf *select-aggregate-analysis* :descriptors))
         (unresolved nil)
         (targets
           (loop for target in (expand-select-targets raw-targets scope)
                 for before = (length descriptors)
                 for raw = (getf target :expr)
                 for parameter = (if (and unknown-output-mode (eq (first raw) :collate))
                                     (query-parameter-under-collation raw)
                                     raw)
                 for defer-p = (and unknown-output-mode *query-parameter-types*
                                    (not (getf target :type)) (untyped-query-parameter-p parameter))
                 for analyzed = (if defer-p
                                    (analyze-target
                                     target scope
                                     (deferred-output-parameter-expression raw parameter unknown-output-mode scope))
                                    (analyze-expanded-target target scope))
                 when (and defer-p (eq unknown-output-mode :text))
                   do (push (cons analyzed raw) unresolved)
                 unless *defer-group-rewrite-p*
                   do (setf (getf analyzed :expr)
                            (rewrite-aggregate-columns (getf analyzed :expr) group-keys scope))
                 when (some-local-plan-expression
                       (lambda (form walk)
                         (declare (ignore walk))
                         (and (eq (first form) :col) (getf (cddr form) :aggregate-output)))
                       (getf analyzed :expr))
                   do (setf (getf analyzed :source-expr)
                            (aggregate-expression-signature (getf analyzed :expr) descriptors)
                            (getf analyzed :aggregate-index) before
                            (getf analyzed :table-oid) 0 (getf analyzed :attnum) 0)
                 collect analyzed)))
    (values targets (coerce descriptors 'list) descriptors (nreverse unresolved))))
