;;;; Canonical SQL for bound expressions and catalog defaults.

(in-package #:pg)

(defun rank-deparsed-call-overloads (stored native arguments argument-order)
  "Resolve the inputs the view will print, using the parser's overload ranking."
  (if argument-order
      (let* ((inputs (mapcar (lambda (item) (nth (car item) arguments)) argument-order))
             (raw (loop for input in inputs for (nil . name) in argument-order
                        collect (if name (list :named-arg name input) input)))
             (candidates
               (nconc (loop for routine in stored
                            for layout = (stored-routine-argument-layout routine raw)
                            when layout collect (list routine layout nil))
                      (loop for builtin in native
                            for candidate = (native-named-routine-candidate builtin raw)
                            when candidate collect candidate))))
        (mapcar #'first (rank-named-routine-inputs candidates inputs)))
      (multiple-value-bind (stored native)
          (visible-positional-routine-overloads stored native (length arguments))
        (rank-positional-callable-candidates arguments arguments stored native t))))

(defun deparsed-native-call-resolves-to-p (oid name arguments &optional argument-order)
  "Check whether the emitted operands still find the bound routine without qualification."
  (let* ((arity (length arguments))
         (stored (stored-routine-candidates name nil arity))
         (candidates (visible-native-call-family name (native-aggregate-window-catalog-candidates name)))
         (native (mapcar #'car (positional-native-overload-signatures candidates arity)))
         (ranked (rank-deparsed-call-overloads stored (visible-native-call-candidates native nil)
                                               arguments argument-order))
         (winner (first ranked)))
    (and (null (rest ranked)) (scalar-builtin-p winner)
         (eql oid (native-implementation-oid winner)))))

(defun catalog-temporal-constant-p (expression)
  "Detect cooked temporal constants whose meaning must survive replay."
  (and (consp expression)
       (or (and (eq (first expression) :const)
                (member (getf (cddr expression) :type)
                        '(:date :time :timetz :timestamp :timestamptz :interval)))
           (and (member (first expression) '(:any :all))
                (consp (fourth expression)) (eq (first (fourth expression)) :scalar-array-const)
                (member (getf (cddddr expression) :element-target)
                        '(:date :time :timetz :timestamp :timestamptz :interval)))
           (catalog-temporal-constant-p (car expression))
           (catalog-temporal-constant-p (cdr expression)))))

(defun catalog-temporal-value-text (value type)
  "Format a temporal value in a session-independent representation."
  (case type
    (:date (sql-date-output value)) (:time (sql-time-output value))
    (:timetz (sql-timetz-output value)) (:timestamp (sql-timestamp-output value nil))
    (:timestamptz (sql-timestamp-output value t)) (:interval (sql-interval-output value))
    (otherwise (ereport "0A000" "cannot serialize temporal array type ~a" type))))

(defun catalog-canonical-constant-sql (expression &optional postfix-cast-p)
  "Render a cooked constant without consulting session format settings."
  (let* ((value (second expression)) (type (getf (cddr expression) :type))
                                     (typmod (or (getf (cddr expression) :typmod) -1))
                                     (type-sql (unless (or (eq type :pg-node-tree)
                                                           (and (eq type :record) (eq value +null+)))
                                                 (if postfix-cast-p
                                                     (sql-format-type-name type typmod)
                                                     (catalog-expression-type-sql type typmod)))))
    (when (eq type :pg-node-tree)
      (unless (eq value +null+) (ereport "0A000" "cannot serialize pg_node_tree constant"))
      (return-from catalog-canonical-constant-sql "NULL"))
    (if (eq value +null+)
        (cond ((null type-sql) "NULL")
              (postfix-cast-p (format nil "NULL::~a" type-sql))
              (t (format nil "CAST(NULL AS ~a)" type-sql)))
        (let ((text (case type
                      (:date (sql-date-output value)) (:time (sql-time-output value))
                      (:timetz (sql-timetz-output value)) (:timestamp (sql-timestamp-output value nil))
                      (:timestamptz (sql-timestamp-output value t))
                      (:interval (sql-interval-output value))
                      ((:date-array :time-array :timetz-array :timestamp-array
                        :timestamptz-array :interval-array)
                       (sql-array-output value #'catalog-temporal-value-text))
                      ((:float4 :float8) (sql-float-output value type 3))
                      (:numeric (sql-numeric-output value))
                      (:bool (if value "true" "false"))
                      ((:int2 :int4 :int8 :oid) (princ-to-string value))
                      ((:text :varchar :name) value)
                      (:regclass (sql-regclass-output value (not postfix-cast-p)))
                      (otherwise (value->text value type)))))
          (format nil (if postfix-cast-p "~a::~a" "CAST(~a AS ~a)")
                  (catalog-sql-literal text) type-sql)))))

(defun catalog-row-constructor-sql (node render)
  "Keep unknown fields untyped when a stored row constructor is reanalyzed."
  (format nil "ROW(~{~a~^, ~})"
          (loop for operand in (second node)
                for field in (getf (cddr node) :fields)
                collect (cond ((not (eq (second field) :unknown)) (funcall render operand))
                              ((eq (second operand) +null+) "NULL")
                              (t (catalog-sql-literal (second operand)))))))

(defun catalog-native-call-name (name signature arguments)
  "Return the visible SQL name and any qualification needed by a bound native call."
  (let ((oid (third (native-procedure-entry name signature))))
    (if oid
        (multiple-value-bind (visible-name namespace)
            (sql-native-routine-visible-identity oid name)
          (values visible-name
                  (when (or (/= namespace 11)
                            (and (not (equal visible-name name))
                                 (not (deparsed-native-call-resolves-to-p oid visible-name arguments))))
                    (sql-regnamespace-output namespace))))
        (values name nil))))

(defun catalog-render-expression-call (node render &optional display-p)
  "Render a callable and preserve omitted slots in a persisted named call."
  (let* ((identifier (if display-p #'catalog-display-identifier #'catalog-sql-quote-ident))
         (options (cdddr node))
         (routine-oid (getf options :routine-oid))
         (routine (when (and *backend* routine-oid)
                    (sql-stored-routine-by-oid routine-oid)))
         (signature (if routine (pg-routine-signature routine) (getf options :routine-signature)))
         (omitted (getf options :routine-omitted-arguments))
         (arguments
           (if (or omitted (getf options :deferred-routine-defaults)
                   (getf options :routine-named-arguments))
               (loop with names = (getf options :routine-named-arguments)
                     for argument in (third node)
                     for slot from 0
                     when (and argument (not (member slot omitted)))
                       collect (let ((name (cdr (assoc slot names))))
                                 (if name
                                     (format nil "~a => ~a" (funcall identifier name)
                                             (funcall render argument))
                                     (funcall render argument))))
               (mapcar render (third node)))))
    (when (and arguments (getf options :variadic))
      (setf (car (last arguments)) (concatenate 'string "VARIADIC " (car (last arguments)))))
    (cond
      (signature
       (format nil "~a.~a(~{~a~^, ~})"
               (funcall identifier (first signature))
               (funcall identifier (second signature)) arguments))
      ((getf options :trigram-operator-p)
       (format nil "(~a % ~a)" (first arguments) (second arguments)))
      ((member (second node) '("greatest" "least") :test #'string=)
       ;; MinMaxExpr is special SQL syntax. A stored function with this
       ;; identifier still renders through its qualified signature above.
       (format nil "~a(~{~a~^, ~})" (string-upcase (second node)) arguments))
      (t
       (let ((types (getf options :builtin-argument-types :unbound)))
         (multiple-value-bind (name moved-schema)
             (if (eq types :unbound)
                 (second node)
                 (catalog-native-call-name (second node) types (third node)))
           (let ((schema (cond (moved-schema (funcall identifier moved-schema))
                               ((if (member display-p '(:index :pretty-index))
                                    (index-native-call-needs-qualification-p name (third node))
                                    (getf options :qualified-native-call))
                                "pg_catalog"))))
             (format nil "~@[~a.~]~a(~{~a~^, ~})" schema
                     (funcall identifier name) arguments))))))))

(defun catalog-render-quantified-comparison (node render index-display-p)
  "Render a quantified comparison using the stored array's element codec."
  (let* ((array (fourth node))
         (element-type (getf (cddddr node) :element-target))
         (array-sql
           (cond
             ((and (consp array) (eq (first array) :scalar-array-const))
              (catalog-sql-literal
               (sql-text-array-output
                (map 'vector (lambda (value)
                               (cond ((eq value +null+) +null+)
                                     ((member element-type '(:date :time :timetz :timestamp :timestamptz :interval))
                                      (catalog-temporal-value-text value element-type))
                                     ((member element-type '(:float4 :float8))
                                      (sql-float-output value element-type 3))
                                     (t (value->text value element-type))))
                     (second array)))))
             ((and (consp array) (eq (first array) :const) (eq (second array) +null+)
                   (not (getf (cddr array) :explicit-cast))) "NULL")
             ((and index-display-p (eq (first array) :const)
                   (sql-array-element-type (expr-type array)))
              (catalog-canonical-constant-sql array t))
             (t (funcall render array)))))
    (when (and index-display-p (eq (first array) :scalar-array-const))
      (setf array-sql
            (format nil "~a::~a" array-sql
                    (sql-type-display-name (sql-array-type element-type)))))
    (format nil "(~a ~a ~a (~a))" (funcall render (third node)) (second node)
            (if (eq (first node) :any) "ANY" "ALL") array-sql)))

(defun catalog-render-binary-expression (node render pretty)
  "Render arithmetic children with the grouping required by their precedence."
  (flet ((precedence (operator)
           (position operator '(("+" "-") ("*" "/" "%"))
                     :test (lambda (name group) (member name group :test #'equal)))))
    (let ((parent (and pretty (eq (first node) :binop) (precedence (second node)))))
      (flet ((operand (child left-p)
               (let ((sql (funcall render child))
                     (priority (and parent (eq (first child) :binop)
                                    (precedence (second child)))))
                 (if (and priority (or (> priority parent)
                                       (and left-p (= priority parent))))
                     (subseq sql 1 (1- (length sql)))
                     sql))))
        (format nil "(~a ~a ~a)" (operand (third node) t) (second node)
                (operand (fourth node) nil))))))

(defun catalog-render-boolean-expression (node render pretty index-display-p)
  "Render Boolean operands in order, preserving the grouping required by their precedence."
  (let ((kind (first node)))
    (flet ((operand (child)
             (let ((sql (funcall render child))
                   (tag (first child)))
               (if (and pretty
                        (or (member tag '(:binop :indeterminate-comparison :is-null :is-bool))
                            (and (member kind '(:and :or)) (member tag '(:and :not)))
                            (and (eq kind :or) (eq tag :or))))
                   (subseq sql 1 (1- (length sql)))
                   sql))))
      (with-output-to-string (stream)
        (flet ((emit-after-op (operator child)
                 (let ((sql (operand child)))
                   (write-string operator stream)
                   (unless (and (plusp (length sql)) (char= (char sql 0) #\Newline))
                     (write-char #\Space stream))
                   (write-string sql stream))))
          (write-char #\( stream)
          (if (eq kind :not)
              (emit-after-op "NOT" (second node))
              (let ((operator (if (eq kind :and) " AND" " OR"))
                    (left (second node))
                    (right (list (third node))))
                ;; The C grammar folds the left spine of equal Boolean operators.
                (when index-display-p
                  (loop while (eq (first left) kind)
                        do (push (third left) right)
                           (setf left (second left))))
                (write-string (operand left) stream)
                (dolist (child right)
                  (emit-after-op operator child))))
          (write-char #\) stream))))))

(defun catalog-index-expression-content (node sql pretty)
  "Remove the outer pair for a pretty expression in a delimited context."
  (if (and pretty
           (member (first node) '(:binop :indeterminate-comparison :and :or :not
                                  :is-null :is-bool :is-json :in :any :all :row-order :unary :concat)))
      (subseq sql 1 (1- (length sql)))
      sql))

(defun catalog-render-case-expression (node render indent pretty)
  "Render either CASE form for catalog display or canonical SQL."
  (let* ((simple-p (eq (first node) :simple-case))
         (searched (if simple-p (third node) node)))
    (flet ((operand (child)
             (let ((sql (catalog-index-expression-content child (funcall render child) pretty)))
               (if (and indent (member (first child) '(:case :simple-case)))
                   sql
                   (concatenate 'string " " sql)))))
      (with-output-to-string (stream)
        (flet ((emit-keyword (text spaces)
                 (if indent
                     (format stream "~%~a~a" (make-string spaces :initial-element #\Space) text)
                     (format stream " ~a" text))))
          (if indent (emit-keyword "CASE" indent) (write-string "(CASE" stream))
          (when simple-p (write-string (operand (second node)) stream))
          (loop for (condition result) in (second searched)
                do (emit-keyword "WHEN" (and indent (+ indent 4)))
                   (format stream "~a THEN~a"
                           (operand (if simple-p (fourth condition) condition))
                           (operand result)))
          (emit-keyword "ELSE" (and indent (+ indent 4)))
          (write-string (operand (third searched)) stream)
          (emit-keyword "END" indent)
          (unless indent (write-char #\) stream)))))))

(defun catalog-render-expression-cast (node operand index-display-p pretty &optional constant-postfix-p)
  "Use catalog type spellings for index inspection and canonical types for replay."
  (let ((options (cddr node)))
    (if (getf options :xid-comparison-p)
        operand
        (let* ((type (getf options :type))
               (typmod (or (getf options :typmod) -1))
               (type-sql (if index-display-p
                             (sql-format-type-name type typmod)
                             (catalog-expression-type-sql type typmod))))
          (if (and index-display-p (eq (first node) :cast)
                   (let ((kind (first (second node))))
                     (or (and constant-postfix-p (member kind '(:const :bool)))
                         (member kind '(:col :binop :concat :unary :func :array-length
                                        :coalesce :nullif :cast)))))
              (format nil "~:[(~a)~;~a~]::~a" pretty operand type-sql)
              (format nil "CAST(~a AS ~a)" operand type-sql))))))

(defun catalog-display-index-constant-sql (node)
  "Label constants whose SQL literal spelling cannot preserve the stored type."
  (let* ((value (second node))
         (type (getf (cddr node) :type)))
    (unless (eq value +null+)
      (case type
        (:bool (return-from catalog-display-index-constant-sql (if value "true" "false")))
        (:numeric
         (let* ((sql (sql-numeric-output value))
                (typmod (or (getf (cddr node) :typmod) -1)))
           (when (and (plusp (length sql)) (digit-char-p (char sql 0))
                      (find-if (lambda (character) (find character ".eE")) sql))
             (return-from catalog-display-index-constant-sql
               (if (minusp typmod) sql
                   (format nil "~a::~a" sql (sql-format-type-name type typmod)))))))))
    (catalog-canonical-constant-sql node t)))

(defvar *catalog-routine-parameter-names* nil
  "Names for positional parameters while rendering a stored SQL function.")

(defvar *catalog-routine-parameter-qualifier* nil
  "Optional routine name for disambiguating parameter names from columns.")

(defun catalog-render-expression-column (attnum table column-renderer display-p)
  (if column-renderer
      (funcall column-renderer attnum)
      (let* ((index (1- attnum))
             (columns (and table (pg-class-columns table))))
        (unless (and columns (<= 0 index) (< index (length columns)))
          (ereport "0A000" "cannot serialize stored expression column"))
        (funcall (if display-p #'catalog-display-identifier #'catalog-sql-quote-ident)
                 (pg-column-name (aref columns index))))))

(defun catalog-render-expression-parameter (position)
  "Use $N for unnamed parameters. Qualify names when a column could hide them."
  (let ((name (nth (1- position) *catalog-routine-parameter-names*)))
    (cond ((null name) (format nil "$~d" position))
          (*catalog-routine-parameter-qualifier*
           (format nil "~a.~a" (catalog-display-identifier *catalog-routine-parameter-qualifier*)
                   (catalog-display-identifier name)))
          (t (catalog-display-identifier name)))))

(defun catalog-render-expression-constant (node display-p index-display-p)
  "Views retain the regclass spelling. Display can omit a redundant
integer cast, while replay must preserve the analyzed type."
  (let ((properties (cddr node))
        (value (second node)))
    (cond ((or (getf properties :view-sequence-oid)
               (getf properties :view-nonsequence-oid)
               (getf properties :view-missing-regclass-oid))
           (catalog-sql-literal (or (getf properties :view-regclass-literal) value)))
          ((and display-p (eq (getf properties :type) :int4)
                (typep value '(integer 0 #x7fffffff)))
           (format nil "~d" value))
          (index-display-p (catalog-display-index-constant-sql node))
          (t (catalog-canonical-constant-sql node)))))

(defun catalog-canonical-expression-sql (expression &optional table column-renderer outer-renderer subquery-renderer row-renderer display-p)
  "Deparse a cooked expression, using COLUMN-RENDERER for query-scope slots.
DISPLAY-P allows minimal identifier quoting and naturally typed integer literals
for catalog output. Replay uses explicit quoting and typed literals."
  (let ((index-display-p (member display-p '(:index :pretty-index :ordinary-view :pretty-view)))
        (pretty (member display-p '(:pretty-index :pretty-view)))
        (case-indent 0))
    (labels ((render (node)
               (let ((sql (render-node node)))
                 (if (member :collate-clause-p node)
                     (format nil "(~a COLLATE ~a~a)" sql (if display-p "" "pg_catalog.")
                             (sql-collation-display-name (expr-collation node)))
                     sql)))
             (render-node (node)
               (unless (consp node) (ereport "0A000" "cannot serialize stored expression ~s" node))
               (case (first node)
                 (:assignment (render (second node)))
                 (:parameter (catalog-render-expression-parameter (second node)))
                 (:outer-ref
                  (unless outer-renderer
                    (ereport "0A000" "cannot serialize an outer reference without its query scope"))
                  (funcall outer-renderer (second node) (third node)))
                 (:subplan
                  (unless subquery-renderer
                    (ereport "0A000" "cannot serialize a subquery without its query scope"))
                  (funcall subquery-renderer (second node)))
                 (:row-order
                  (format nil "(ROW(~{~a~^, ~}) ~a ROW(~{~a~^, ~}))"
                          (mapcar #'render (third node)) (second node) (mapcar #'render (fourth node))))
                 (:row-constructor (catalog-row-constructor-sql node #'render))
                 (:tableoid
                  (cond (row-renderer
                         (funcall row-renderer (getf (cddr node) :source-index) "tableoid"))
                        (table "tableoid")
                        (t (ereport "0A000" "tableoid requires a relation name for deparsing"))))
                 (:whole-row
                  (unless row-renderer
                    (ereport "0A000" "cannot serialize a whole row without its query scope"))
                  (funcall row-renderer (getf (cdddr node) :source-index)))
                 (:const (catalog-render-expression-constant node display-p index-display-p))
                 (:bool (if index-display-p
                            (if (second node) "true" "false")
                            (if (second node) "TRUE" "FALSE")))
                 (:col (catalog-render-expression-column (second node) table column-renderer display-p))
                 ((:cast :join-relabel)
                  (catalog-render-expression-cast node (render (second node)) index-display-p pretty
                                                  (member display-p '(:ordinary-view :pretty-view))))
                 (:unary (format nil "(~a ~a)" (second node) (render (third node))))
                 ((:binop :indeterminate-comparison)
                  (catalog-render-binary-expression node #'render (eq display-p :pretty-index)))
                 (:concat (format nil "(~a || ~a)" (render (second node)) (render (third node))))
                 ((:and :or :not)
                  (catalog-render-boolean-expression node #'render pretty index-display-p))
                 (:is-null (format nil "(~a IS ~aNULL)" (render (second node)) (if (third node) "NOT " "")))
                 (:is-json
                  (format nil "(~a IS JSON~a~a)" (render (second node))
                          (case (third node)
                            (:array " ARRAY") (:object " OBJECT") (:scalar " SCALAR")
                            (otherwise ""))
                          (if (fourth node) " WITH UNIQUE KEYS" "")))
                 (:is-bool (format nil "(~a IS ~a~a)" (render (second node))
                                   (if (third node) "NOT " "") (case (fourth node)
                                                                 (:unknown "UNKNOWN")
                                                                 ((nil) "FALSE")
                                                                 (otherwise "TRUE"))))
                 (:in (format nil "(~a ~aIN (~{~a~^, ~}))" (render (second node))
                              (if (fourth node) "NOT " "") (mapcar #'render (third node))))
                 ((:any :all) (catalog-render-quantified-comparison
                               node #'render (member display-p '(:index :pretty-index))))
                 (:array (if (second node)
                             (format nil "ARRAY[~{~a~^, ~}]" (mapcar #'render (second node)))
                             "CAST('{}' AS text[])"))
                 (:record-field
                  (let* ((record (second node))
                         (call (and (eq (first record) :col)
                                    (getf (cddr record) :set-function-expression)))
                         (fields (getf (cdddr (or call record)) :fields))
                         (field (nth (third node) fields)))
                    (unless field (ereport "0A000" "cannot serialize stored record field"))
                    (format nil "(~a).~a" (render record) (funcall (if display-p #'catalog-display-identifier #'catalog-sql-quote-ident)
                                                                   (first field)))))
                 (:array-slice
                  (format nil "(~a)~{[~a:~a]~}" (render (second node))
                          (loop for (lower upper) in (third node)
                                append (list (if lower (render lower) "")
                                             (if upper (render upper) "")))))
                 (:array-subscript (format nil "(~a)~{[~a]~}" (render (second node))
                                           (mapcar #'render (third node))))
                 (:array-length
                  (multiple-value-bind (name schema)
                      (catalog-native-call-name "array_length" '(:anyarray :int4)
                                                (list (second node) (third node)))
                    (let ((identifier (if display-p #'catalog-display-identifier #'catalog-sql-quote-ident)))
                      (format nil "~@[~a.~]~a(~a, ~a)"
                              (when schema (funcall identifier schema))
                              (if (string= name "array_length") name (funcall identifier name))
                              (render (second node)) (render (third node))))))
                 ((:func :single-record :set-func)
                  (when (and (eq (first node) :set-func) (null column-renderer))
                    (ereport "0A000" "cannot serialize a set-returning call outside a query"))
                  (catalog-render-expression-call node #'render display-p))
                 (:join-coalesce
                  (format nil "COALESCE(~a, ~a)" (render (second node)) (render (third node))))
                 (:coalesce (format nil "COALESCE(~{~a~^, ~})" (mapcar #'render (second node))))
                 (:nullif (format nil "NULLIF(~a, ~a)" (render (second node)) (render (third node))))
                 ((:simple-case :case)
                  (if index-display-p
                      (let ((indent case-indent))
                        (incf case-indent 4)
                        (unwind-protect
                             (catalog-render-case-expression node #'render indent pretty)
                          (setf case-indent indent)))
                      (catalog-render-case-expression node #'render nil nil)))
                 (otherwise (ereport "0A000" "cannot serialize stored expression node ~a" (first node))))))
      (render expression))))

(defun catalog-column-default-display-sql (column)
  "Render the column's persisted default without evaluating it."
  (cond ((pg-column-default-sql column)
         (let* ((expression (pg-column-default-expression column))
                (value (if (eq (first expression) :assignment) (second expression) expression)))
           (cond ((and (eq (first value) :const)
                       (member (expr-type value) '(:name :name-array :inet :inet-array :oid :oid-array :xid :xid-array :oid8 :oid8-array :xid8 :xid8-array :pg-lsn :pg-lsn-array :regcollation :regcollation-array))
                       (eq (expr-type expression) (expr-type value)))
                  (catalog-canonical-constant-sql value t))
                 ((and expression
                       (or (catalog-temporal-constant-p expression)
                           (and *backend*
                                (some-local-plan-expression
                                 (lambda (node walk)
                                   (declare (ignore walk))
                                   (when (eq (first node) :func)
                                     (let* ((oid (getf (cdddr node) :routine-oid))
                                            (routine (when oid (sql-stored-routine-by-oid oid))))
                                       (and routine
                                            (not (equal (getf (cdddr node) :routine-signature)
                                                        (pg-routine-signature routine)))))))
                                 expression))))
                  (catalog-canonical-expression-sql expression))
                 (t (pg-column-default-sql column)))))
        ((pg-column-default-sequence-name column)
         (format nil "nextval(~a)" (catalog-sql-literal (pg-column-default-sequence-name column))))))
