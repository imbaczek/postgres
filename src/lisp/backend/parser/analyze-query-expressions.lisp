;;;; Recursive expression analysis, ordered-set and window dispatch and ORDER BY.

(in-package #:pg)

(defun sql-integer-literal-type (value)
  "Classify an unquoted integer for analysis and subsequent literal binding."
  (cond ((<= +int4-min+ value +int4-max+) :int4)
        ((<= +int8-min+ value +int8-max+) :int8)
        (t :numeric)))

(defun analyze-constant-expression (expr)
  (let ((v (second expr)))
    (cond
      ((eq v +null+) (list :const v :type :text :typmod -1))
      ((integerp v)
       (list :const v :type (sql-integer-literal-type v) :typmod -1))
      ((stringp v) (list :const v :type :text :typmod -1))
      (t (list :const v :type :text :typmod -1)))))

(defun analyze-explicit-collation (expression scope)
  "Validate and mark a COLLATE clause on an analyzed expression."
  (when (and *prepared-coercions*
             (not *record-prepared-coercions-p*)
             (gethash expression *prepared-coercions*))
    ;; Parse coerced an unknown parameter to a noncollatable type.
    (return-from analyze-explicit-collation
      (analyze-expr (query-parameter-under-collation expression) scope)))
  (let* ((operand (analyze-expr (second expression) scope))
         (type (expr-type operand)))
    (unless (plusp (sql-type-collation-oid type))
      (ereport "42804" "collations are not supported by type ~a" (sql-type-display-name type)))
    (let* ((oid (resolve-sql-collation (or (third expression) "default") (fourth expression)))
           (copy (copy-list operand))
           (collation (member :collation-oid copy)))
      (if collation
          (setf (second collation) oid
                (second (member :explicit-collation-p copy)) t)
          (annotate-expression-collation copy oid t))
      ;; Explicit strength also propagates to parents. Keep the clause at
      ;; its syntactic site for serialization.
      (unless (member :collate-clause-p copy)
        (nconc copy (list :collate-clause-p t)))
      copy)))

(defun analyze-unary-expression (expr table)
  (let* ((operator (second expr))
         (operand (third expr))
         (e (progn
              (when (and *query-parameter-types* (untyped-query-parameter-p operand))
                (cond ((member operator '("+" "@" "|/" "||/") :test #'string=)
                       (infer-query-parameter-type operand :float8))
                      ((member operator '("-" "~") :test #'string=)
                       (report-operator-resolution-error
                        operator (list (list :const +null+ :type :text)) t))))
              (analyze-expr operand table))))
    (when (string= operator "+")
      (unless (or (in-unknown-constant-p e)
                  (sql-catalog-prefix-operator operator (expr-type e)))
        (report-operator-resolution-error operator (list e)))
      (let ((operand (if (in-unknown-constant-p e) (coerce-common-expression e :float8) e)))
        (return-from analyze-unary-expression
          (list :unary operator operand :type (expr-type operand) :typmod -1))))
    (when (member operator '("@" "|/" "||/") :test #'string=)
      ;; parse_oper.c's left_oper selects a pg_operator candidate before coercion;
      ;; operand analysis comes first, and input conversion precedes execution.
      (unless (or (in-unknown-constant-p e)
                  (member (expr-type e) '(:int2 :int4 :int8 :numeric :float4 :float8)))
        (report-operator-resolution-error (second expr) (list e)))
      ;; Share function coercion while retaining operator identity for grouping.
      (let ((operand (if (string= (second expr) "@")
                         (first (third (analyze-basic-numeric-function "abs" (list e))))
                         (coerce-common-expression e :float8))))
        (return-from analyze-unary-expression
          (list :unary (second expr) operand :type (expr-type operand) :typmod -1))))
    (when (string= (second expr) "~")
      (when (in-unknown-constant-p e)
        (report-operator-resolution-error "~" (list e) t))
      (when (eq (expr-type e) :varbit)
        (setf e (coerce-common-expression e :bit)))
      (unless (sql-catalog-prefix-operator operator (expr-type e))
        (report-operator-resolution-error (second expr) (list e)))
      (return-from analyze-unary-expression
        (list :unary "~" e :type (expr-type e) :typmod -1)))
    (unless (string= (second expr) "-")
      (ereport "42883" "operator does not exist: ~a ~a" (second expr) (typed-arg-name e)))
    (when (in-unknown-constant-p e)
      (report-operator-resolution-error "-" (list e) t))
    (unless (sql-catalog-prefix-operator operator (expr-type e))
      (report-operator-resolution-error "-" (list e)))
    (list :unary operator e :type (expr-type e) :typmod -1)))

(defun check-function-call-arity (call scope)
  "Reject oversized calls after analyzing inputs and FILTER, as ParseFuncOrColumn does."
  (when (and (nthcdr +max-routine-input-arguments+ (third call))
             (not (getf (cdddr call) :minmax-syntax-p)))
    (dolist (argument (third call))
      (let ((input (if (eq (first argument) :named-arg) (third argument) argument)))
        (unless (untyped-query-parameter-occurrence-p input)
          (analyze-expr input scope))))
    (analyze-aggregate-filter call scope)
    (ereport "54023" "cannot pass more than ~d arguments to a function"
             +max-routine-input-arguments+)))

(defun validate-ordered-set-inputs (call descriptor arguments qualified-name)
  "Check the direct-argument split after callable ranking has selected a signature."
  (let* ((direct-count (length (third call)))
         (sort-arguments (nthcdr direct-count arguments))
         (sort-count (length sort-arguments))
         (hypothetical-p (equal (scalar-builtin-argument-types descriptor) '(:variadic-any)))
         (expected (if hypothetical-p sort-count (if (string= (scalar-builtin-name descriptor) "mode") 0 1))))
    (unless (= direct-count expected)
      (ereport "42883" "function ~a(~a) does not exist"
               qualified-name (call-signature arguments)
               :hint (if hypothetical-p
                         (format nil "To use the hypothetical-set aggregate ~a, the number of hypothetical direct arguments (here ~d) must match the number of ordering columns (here ~d)."
                                 qualified-name direct-count sort-count)
                         (format nil "There is an ordered-set aggregate ~a, but it requires ~d direct argument~:p, not ~d."
                                 qualified-name expected direct-count))))
    (when (getf (cdddr call) :null-treatment)
      (ereport "42809" "aggregate functions do not accept RESPECT/IGNORE NULLS"))))

(defun resolve-within-group-call (call inputs arguments schema over-p)
  "Select the callable before checking whether it requires or accepts WITHIN GROUP."
  (let* ((name (second call))
         (qualified-name (if schema (format nil "~a.~a" schema name) name))
         (arity (length inputs))
         (within-group-p (getf (cdddr call) :call-within-group))
         (saved (native-aggregate-window-binding call))
         (bound-p (and (consp saved) (eq (first saved) :native-aggregate-window)))
         (aggregates
           (if bound-p
               (list (sql-native-procedure-by-oid (second saved)))
               (if (native-call-namespace-overrides-p)
                   (native-aggregate-window-catalog-candidates name)
                   (let ((hypothetical
                           (when (assoc name +hypothetical-aggregate-kinds+ :test #'equal)
                             (find-native-aggregate-window-descriptor name '(:variadic-any)))))
                     (if hypothetical
                         (adjoin hypothetical (aggregate-call-candidates name arity))
                         (aggregate-call-candidates name arity))))))
         (stored (unless bound-p (stored-routine-candidates name schema arity)))
         (candidates
           (if bound-p aggregates
               (visible-native-call-family name aggregates)))
         (signatures (positional-native-overload-signatures (remove nil candidates) arity)))
    (when (and schema (not (sql-namespace-oid schema)))
      (ereport "3F000" "schema ~s does not exist" schema))
    (multiple-value-bind (stored native)
        (if bound-p
            (values nil (mapcar #'car signatures))
            (visible-positional-routine-overloads stored (mapcar #'car signatures) arity schema))
      (let* ((ranked (rank-positional-callable-candidates inputs arguments stored native t))
             (selected (select-ranked-callable qualified-name ranked arguments))
             (descriptor (cdr (assoc selected signatures)))
             (implementation (when descriptor (scalar-builtin-name descriptor)))
             (hypothetical-kind
               (when (and descriptor
                          (equal (scalar-builtin-argument-types descriptor) '(:variadic-any)))
                 (cdr (assoc implementation +hypothetical-aggregate-kinds+ :test #'equal)))))
        (when (pg-routine-p selected)
          (check-stored-routine-call-kind selected nil qualified-name arguments nil))
        (cond
          ((and (member descriptor aggregates)
                (or hypothetical-kind
                    (member implementation '("mode" "percentile_disc" "percentile_cont") :test #'equal)))
           (unless within-group-p
             (ereport "42809" "WITHIN GROUP is required for ordered-set aggregate ~a" qualified-name))
           (when over-p
             (ereport "0A000" "OVER is not supported for ordered-set aggregate ~a" qualified-name))
           (validate-ordered-set-inputs call descriptor arguments qualified-name)
           (cond ((equal implementation "mode") :mode)
                 (hypothetical-kind hypothetical-kind)
                 (t
                  (let ((types (scalar-builtin-argument-types descriptor)))
                    (if (equal implementation "percentile_disc")
                        (values :percentile-disc nil (first types))
                        (values :percentile-cont (second types) (first types)))))))
          ((not within-group-p) nil)
          ((and descriptor (member descriptor aggregates))
           (if (eql #\w (native-implementation-prokind descriptor))
               (if over-p
                   (ereport "42809" "window function ~a cannot have WITHIN GROUP" qualified-name)
                   (ereport "42809" "window function ~a requires an OVER clause" qualified-name))
               (ereport "42809" "~a is not an ordered-set aggregate, so it cannot have WITHIN GROUP"
                        qualified-name)))
          (t
           (ereport "42809" "WITHIN GROUP specified, but ~a is not an aggregate function"
                    qualified-name)))))))

(defun analyze-within-group-inputs (call scope &optional over-p)
  "Analyze direct arguments, sort operands and FILTER in routine lookup order."
  (let* ((order (getf (cdddr call) :call-within-group))
         (inputs (append (third call) (mapcar (lambda (item) (getf item :expr)) order)))
         (lookup-call (list* :func (second call) inputs (cdddr call)))
         (filter nil))
    (check-function-call-arity lookup-call scope)
    (multiple-value-bind (arguments names unresolved)
        (analyze-catalog-call-inputs inputs scope :defer-untyped-p t
                                                  :before-named-validation
                                                  (lambda () (setf filter (analyze-aggregate-filter call scope))))
      (declare (ignore names))
      (multiple-value-bind (kind sort-type fraction-type)
          (resolve-within-group-call call inputs arguments (getf (cdddr call) :schema) over-p)
        (flet ((coerce-argument (position type)
                 (if (nth position unresolved)
                     (resolve-deferred-query-parameter (nth position inputs) type scope)
                     (coerce-scalar-builtin-argument (nth position arguments) type))))
          (if (hypothetical-aggregate-kind-p kind)
              (let ((width (length (third call))) (direct-args nil) (sort-args nil))
                (loop for index below width
                      for direct in arguments
                      for sort in (nthcdr width arguments)
                      for type = (common-expression-type (list sort direct) "WITHIN GROUP")
                      do (push (coerce-argument index type) direct-args)
                         (push (coerce-argument (+ width index) type) sort-args))
                (analyze-aggregate-call call scope (nreverse sort-args) nil filter kind
                                        (nreverse direct-args)))
              (let* ((input (if sort-type (coerce-argument 1 sort-type) (car (last arguments))))
                     (direct-args (when fraction-type (list (coerce-argument 0 fraction-type)))))
                (when (in-unknown-constant-p input)
                  (ereport "42804" "could not determine polymorphic type because input has type unknown"))
                (analyze-aggregate-call call scope (list input) nil filter kind direct-args))))))))

(defun catalog-aggregate-overload-candidates (expr)
  "Return catalog aggregate candidates when a rename can change call classification."
  (let* ((binding (native-aggregate-window-binding expr))
         (name (second expr)))
    (cond
      ((and (consp binding) (eq (first binding) :native-aggregate-window))
       (let ((native (sql-native-procedure-by-oid (second binding))))
         (when (and native (not (equal name (scalar-builtin-name native))))
           (list native))))
      ((and (null binding) (native-call-namespace-overrides-p))
       (let ((aggregates (native-aggregate-window-catalog-candidates name)))
         (when (and aggregates
                    (some (lambda (entry) (not (equal name (first entry))))
                          (visible-native-procedure-entries name)))
           aggregates))))))

(defun rank-renamed-aggregate-overloads (expr scope aggregates)
  "Rank a renamed aggregate or a competing callable while analyzing operands once."
  (let* ((name (second expr))
         (raw (third expr))
         (options (cdddr expr))
         (schema (getf options :schema))
         (binding (native-aggregate-window-binding expr))
         (stored (unless binding (stored-routine-candidates name schema (length raw))))
         (native (if binding aggregates
                     (visible-native-call-candidates
                      (visible-native-call-family name aggregates)
                      schema)))
         (filter nil)
         (before-lookup
           (when (or schema (getf options :call-filter))
             (lambda ()
               (when (getf options :call-filter)
                 (setf filter (analyze-aggregate-filter expr scope)))
               (when (and schema (not (sql-namespace-oid schema)))
                 (ereport "3F000" "schema ~s does not exist" schema))))))
    (if (find :named-arg raw :key #'first)
        (multiple-value-bind (result arguments descriptor argument-order)
            (rank-mixed-named-routines name raw scope stored native options
                                       :aggregate-p t :before-lookup before-lookup)
          (values result descriptor arguments nil filter argument-order))
        (let ((signatures (positional-native-overload-signatures
                           native (length raw) (getf options :variadic))))
          (multiple-value-bind (stored-visible native-visible)
              (if binding (values nil (mapcar #'car signatures))
                  (visible-positional-routine-overloads
                   stored (mapcar #'car signatures) (length raw) schema (getf options :variadic)))
            (multiple-value-bind (result arguments ranked unresolved)
                (rank-mixed-positional-routines name raw scope stored-visible native-visible
                                                options t before-lookup t)
              (when result
                (return-from rank-renamed-aggregate-overloads (values result nil nil nil filter)))
              (let* ((qualified (if schema (format nil "~a.~a" schema name) name))
                     (effective (select-ranked-callable qualified ranked arguments)))
                (values nil (cdr (assoc effective signatures)) arguments unresolved filter nil))))))))

(defun selected-window-call-kind (descriptor call)
  "Validate a resolved callable's OVER clause and return its execution kind."
  (let ((implementation (scalar-builtin-name descriptor)))
    (case (native-implementation-prokind descriptor)
      (#\a
       (values (or (aggregate-call-kind-for-name implementation (third call) nil)
                   (ereport "42809" "WITHIN GROUP is required for ordered-set aggregate ~@[~a.~]~a"
                            (getf (cdddr call) :schema) (second call)))
               t))
      (#\w (ranking-window-kind-for-name implementation))
      (otherwise (reject-scalar-over-call call)))))

(defun analyze-renamed-aggregate-overload (expr scope candidates)
  "Dispatch a renamed callable using its selected canonical catalog identity."
  (multiple-value-bind (stored descriptor arguments unresolved filter)
      (rank-renamed-aggregate-overloads expr scope candidates)
    (when stored
      (let* ((options (cdddr stored))
             (oid (getf options :routine-oid))
             (routine (when oid (sql-stored-routine-by-oid oid))))
        (when routine
          (record-view-call-site-binding expr (cons oid (getf options :routine-signature)) options)
          (record-prepared-routine-selection expr routine)))
      (return-from analyze-renamed-aggregate-overload stored))
    (let ((name (second expr))
          (schema (getf (cdddr expr) :schema)))
      (case (native-implementation-prokind descriptor)
        (#\a
         (unless (aggregate-call-kind-for-name (scalar-builtin-name descriptor) (third expr) nil)
           (ereport "42809" "WITHIN GROUP is required for ordered-set aggregate ~@[~a.~]~a" schema name))
         (analyze-aggregate-call expr scope arguments unresolved filter nil nil descriptor))
        (#\w
         (ereport "42809" "window function ~@[~a.~]~a requires an OVER clause" schema name))
        (otherwise
         (reject-scalar-call-aggregate-decorations expr)
         (let* ((types (positional-routine-parameter-types descriptor arguments (getf (cdddr expr) :variadic)))
                (resolved (if (some #'identity unresolved)
                              (loop for input in (third expr) for argument in arguments
                                    for pending in unresolved for type in types
                                    collect (if pending (resolve-deferred-query-parameter input type scope)
                                                argument))
                              arguments))
                (result (analyze-selected-native-call expr scope schema (list descriptor) resolved t))
                (binding (analyzed-native-call-binding expr result (cdddr result))))
           (record-view-call-site-binding expr binding (cdddr result))
           (record-prepared-routine-selection expr binding)
           result))))))

(defun analyze-function-call-expression (expr table)
  (when (getf (cdddr expr) :merge-action-syntax)
    (unless *merge-returning-action-slot*
      (ereport "42601" "MERGE_ACTION() can only be used in the RETURNING list of a MERGE command"))
    (return-from analyze-function-call-expression
      (select-outer-reference
       (list :col (cdr *merge-returning-action-slot*) :type :text :typmod -1 :attnum 0)
       (- *select-cte-level* (car *merge-returning-action-slot*)))))
  (when (getf (cdddr expr) :call-within-group)
    (return-from analyze-function-call-expression (analyze-within-group-inputs expr table)))
  (check-function-call-arity expr table)
  (let ((candidates (catalog-aggregate-overload-candidates expr)))
    (when candidates
      (return-from analyze-function-call-expression
        (analyze-renamed-aggregate-overload expr table candidates))))
  (if (raw-aggregate-kind expr)
      (multiple-value-bind (stored arguments unresolved argument-order filter)
          (analyze-competing-stored-aggregate-name expr table)
        (declare (ignore argument-order))
        (or (when stored
              (analyze-aggregate-filter expr table)
              (reject-scalar-call-aggregate-decorations expr)
              stored)
            (analyze-aggregate-call expr table arguments unresolved filter)))
      (let* ((lookup-arguments
               (let* ((inputs (third expr))
                      (options (cdddr expr))
                      (ordered-set-name-p
                        (and (or (member (second expr) '("mode" "percentile_disc" "percentile_cont") :test #'equal)
                                 (and inputs (assoc (second expr) +hypothetical-aggregate-kinds+ :test #'equal)))
                             (not (getf options :variadic))
                             (not (find :named-arg inputs :key #'first)))))
                 (when (or ordered-set-name-p (getf options :call-filter))
                   ;; Keep the argument types seen before FILTER can infer parameters.
                   (let ((arguments
                           (analyze-catalog-call-inputs
                            inputs table :defer-untyped-p t
                            :before-named-validation (lambda () (analyze-aggregate-filter expr table)))))
                     (when ordered-set-name-p
                       (resolve-within-group-call expr inputs arguments (getf options :schema) nil))
                     arguments))))
             (result (analyze-scalar-call-site expr table lookup-arguments)))
        (reject-scalar-call-aggregate-decorations expr)
        (when (and (member *persistent-expression-context* '(:routine-default :table-expression))
                   (equal (getf (cdddr expr) :schema) "pg_catalog")
                   (eq (first result) :func))
          (setf (getf (cdddr result) :qualified-native-call) t))
        result)))

(defun analyze-json-predicate (expression scope)
  (destructuring-bind (operator raw kind unique-keys-p) expression
    (let* ((input (or (analyze-common-type-input raw scope t)
                      (resolve-deferred-query-parameter raw :text scope)))
           (type (expr-type input)))
      (cond ((or (in-unknown-constant-p input) (eq :string (sql-type-category type)))
             (setf input (coerce-common-expression input :text)))
            ((not (member type '(:bytea :json :jsonb)))
             (ereport "42804" "cannot use type ~a in IS JSON predicate" (typed-arg-name input))))
      (list operator input kind unique-keys-p :type :bool :typmod -1))))

(defun analyze-expr (expr table)
  "Resolve column references and annotate expression types."
  (case (first expr)
    (:parameter
     (let ((type (query-parameter-slot (second expr) *query-parameter-types*)))
       (unless type (report-unresolved-query-parameter (second expr)))
       (make-analyzed-query-parameter (second expr) type)))
    (:plpgsql-parameter
     (let* ((position (second expr))
            (variable (find-plpgsql-variable (plpgsql-positional-name position)))
            (slot (and variable (plpgsql-variable-argument-slot variable))))
       (cond (slot (note-plpgsql-call-destination
                    (make-analyzed-query-parameter (1+ slot) (plpgsql-variable-type variable))
                    variable))
             (variable (plpgsql-variable-expression variable))
             (t (ereport "42P02" "there is no parameter $~a" position)))))
    (:sublink (analyze-sublink expr table))
    (:window (analyze-window-call expr table))
    (:const
     (let ((constant (analyze-constant-expression expr)))
       (when (and *view-constant-sources* (stringp (second expr)))
         (setf (gethash constant *view-constant-sources*) expr
               (gethash (second constant) *view-constant-sources*) expr))
       constant))
    (:view-bound-constant (copy-list (second expr)))
    (:view-unresolved-regclass
     (list :const (second expr) :type :text :typmod -1 :explicit-cast t
           :view-missing-regclass-oid (third expr)))
    (:view-bound-nonsequence
     (let* ((oid (third expr))
            (table (or (find-table-by-oid oid) (lookup-sql-system-relation oid)))
            (index (unless table (find-index-by-oid oid)))
            (name (cond (table (pg-class-name table)) (index (pg-index-name index)))))
       (unless name (ereport "42P01" "view references missing relation with OID ~d" oid))
       (list :const name :type :text :typmod -1 :explicit-cast t :view-nonsequence-oid oid
             :view-regclass-literal (when (fourth expr) (format nil "~d" oid)))))
    (:view-bound-sequence
     (destructuring-bind (tag name oid &optional numeric-oid) expr
       (declare (ignore tag))
       (multiple-value-bind (resolved sequence) (check-sequence-function-relation name t)
         (unless (eql oid (pg-sequence-oid sequence))
           (ereport "42P01" "view references missing sequence with OID ~d" oid))
         (list :const resolved :type :text :typmod -1 :explicit-cast t
               :view-sequence-oid oid
               :view-regclass-literal (when numeric-oid (format nil "~d" numeric-oid))))))
    ;; The executor builds this node from an already typed parent key.
    (:foreign-key-datum (list :const (second expr) :type (third expr) :typmod -1))
    (:numeric-literal
     (list :const (sql-numeric-input (second expr)) :type :numeric :typmod -1))
    (:bit-literal
     (list :const (sql-bit-input (second expr)) :explicit-cast t :type :bit :typmod -1))
    (:coalesce (analyze-coalesce-expression expr table))
    (:nullif (analyze-nullif-expression expr table))
    ((:collate :default-collation) (analyze-explicit-collation expr table))
    (:case (analyze-case-expression expr table))
    (:simple-case (analyze-simple-case-expression expr table))
    (:array-literal (analyze-array-literal expr table))
    (:array-subscript (analyze-array-subscript expr table))
    (:array-slice (analyze-array-slice expr table))
    ((:any :all) (analyze-any-expression expr table))
    (:cast (analyze-cast-expression expr table))
    (:record-field (analyze-record-field expr table))
    (:single-record
     (let ((call (analyze-expr (second expr) table)))
       (if (eq (first call) :set-func) call
           (cons :single-record (cdr call)))))
    (:bool
     (list :bool (second expr) :type :bool :typmod -1))
    (:column (analyze-column-in-context expr table))
    (:row-constructor
     (let* ((fields (analyze-row-fields expr table))
            (descriptors
              (loop for field in fields for index from 1
                    collect (list (format nil "f~d" index)
                                  (if (in-unknown-constant-p field) :unknown (expr-type field))
                                  (expr-typmod field)))))
       (list :row-constructor fields :type :record :typmod -1 :fields descriptors)))
    (:whole-row (resolve-select-whole-row table (second expr)))
    (:binop (analyze-binop-expression expr table))
    (:unary (analyze-unary-expression expr table))
    ((:and :or :not) (analyze-boolean-expression expr table))
    (:in (analyze-in-expression expr table))
    (:is-null
     (list :is-null (analyze-type-neutral-expression (second expr) table) (third expr)
           :type :bool :typmod -1))
    (:is-bool
     (list :is-bool (analyze-boolean-operand (second expr) table "IS")
           (third expr)
           (fourth expr) :type :bool :typmod -1))
    (:is-json (analyze-json-predicate expr table))
    (:func (analyze-function-call-expression expr table))
    (:count-star
     (analyze-aggregate-call expr table))
    (t
     (ereport "XX000" "cannot analyze expression ~a" expr))))

(defun analyze-order-expression (raw scope targets &optional (test #'selected-expression-equal-p))
  "Reuse complete selected expressions, discarding only unused probe transitions."
  ;; A probe can add transitions or window descriptors; roll them back only when
  ;; the complete expression matches a target (parse_clause.c SQL99 matching).
  (let* ((key-targets *window-key-targets*)
         (contexts (if *select-analysis-frame*
                       (loop for frame = *select-analysis-frame* then (getf frame :parent)
                             while frame collect frame)
                       (list *select-aggregate-analysis*)))
         (snapshots (loop for context in (append contexts
                                                 (list (list :descriptors *select-window-functions*)
                                                       (list :descriptors *select-window-specifications*)))
                          for descriptors = (getf context :descriptors)
                          when (and descriptors (array-has-fill-pointer-p descriptors))
                            collect (cons descriptors (fill-pointer descriptors))))
         (expression (if (and *query-parameter-types* (untyped-query-parameter-p raw))
                         (resolve-deferred-query-parameter raw :text scope)
                         (analyze-expr raw scope)))
         (position (position expression targets
                             :key (lambda (target) (getf target :expr))
                             :test test)))
    (if position
        (progn
          (setf *window-key-targets* key-targets)
          (dolist (snapshot snapshots)
            (setf (fill-pointer (car snapshot)) (cdr snapshot)))
          (getf (nth position targets) :expr))
        expression)))

(defun analyze-aggregate-order
    (order scope targets group-keys &optional descriptors allow-new record-positions-p)
  "Analyze ORDER BY in the aggregate context and rewrite grouped columns."
  (let ((*select-aggregate-analysis*
          (if *defer-group-rewrite-p* *select-analysis-frame*
              (list :group-keys group-keys :descriptors
                    (if (vectorp descriptors) descriptors (coerce descriptors 'vector)))))
        (*aggregate-order-mode* (if allow-new :allow-new :existing-only)))
    (flet ((rewrite (expression)
             (rewrite-aggregate-columns expression group-keys scope)))
      (declare (dynamic-extent #'rewrite))
      (analyze-order order scope targets record-positions-p
                     (unless *defer-group-rewrite-p* #'rewrite)))))

(defun analyze-order (order table targets &optional record-positions-p rewrite)
  ;; Earlier hidden ORDER targets also participate in SQL99 expression matching.
  (let ((*select-set-functions-allowed-p* t)
        (seen nil)
        (result nil)
        (positions nil))
    (dolist (item order (values (nreverse result) (nreverse positions)))
      (multiple-value-bind (position selected-p)
          (selected-order-target-position item targets)
        (let* ((expression (if selected-p (getf (nth position targets) :expr)
                               (analyze-order-expression (getf item :expr) table
                                                         (append targets seen)
                                                         (if record-positions-p #'distinct-on-expression-equal-p
                                                             #'selected-expression-equal-p))))
               (target-position
                 (or position
                     (when record-positions-p
                       (position expression targets :key (lambda (target) (getf target :expr))))))
               (duplicate (if record-positions-p
                              (find-if (lambda (target)
                                         (and (eq expression (getf target :expr))
                                              (eql target-position (getf target :order-position))))
                                       seen)
                              (find expression seen :key (lambda (target) (getf target :expr))
                                                    :test #'eq))))
          (unless duplicate
            (push (if record-positions-p (list :expr expression :order-position target-position)
                      (list :expr expression))
                  seen)
            (when record-positions-p (push target-position positions))
            (push (cons (if (and rewrite (not selected-p)) (funcall rewrite expression) expression)
                        (analyzed-order-direction item))
                  result)))))))
