;;;; catalog-replication-schema.lisp -- Canonical schema SQL and logical replication bootstrap.

(in-package #:pg)

(defun catalog-sql-quote-ident (name)
  (with-output-to-string (stream)
    (write-char #\" stream)
    (loop for char across name
          do (when (char= char #\") (write-char #\" stream))
             (write-char char stream))
    (write-char #\" stream)))

(defparameter +sql-keywords-needing-identifier-quotes+
  (loop with keywords = (make-hash-table :test #'equal)
        for name in
        '("all" "analyse" "analyze" "and" "any" "array" "as" "asc"
          "asymmetric" "authorization" "between" "bigint" "binary" "bit" "boolean" "both"
          "case" "cast" "char" "character" "check" "coalesce" "collate" "collation"
          "column" "concurrently" "constraint" "create" "cross" "current_catalog" "current_date" "current_role"
          "current_schema" "current_time" "current_timestamp" "current_user" "dec" "decimal" "default" "deferrable"
          "desc" "distinct" "do" "else" "end" "except" "exists" "extract"
          "false" "fetch" "float" "for" "foreign" "freeze" "from" "full"
          "grant" "greatest" "group" "grouping" "having" "ilike" "in" "initially"
          "inner" "inout" "int" "integer" "intersect" "interval" "into" "is"
          "isnull" "join" "json" "json_array" "json_arrayagg" "json_exists" "json_object" "json_objectagg"
          "json_query" "json_scalar" "json_serialize" "json_table" "json_value" "lateral" "leading" "least"
          "left" "like" "limit" "localtime" "localtimestamp" "merge_action" "national" "natural"
          "nchar" "none" "normalize" "not" "notnull" "null" "nullif" "numeric"
          "offset" "on" "only" "or" "order" "out" "outer" "overlaps"
          "overlay" "placing" "position" "precision" "primary" "real" "references" "returning"
          "right" "row" "select" "session_user" "setof" "similar" "smallint" "some"
          "substring" "symmetric" "system_user" "table" "tablesample" "then" "time" "timestamp"
          "to" "trailing" "treat" "trim" "true" "union" "unique" "user"
          "using" "values" "varchar" "variadic" "verbose" "when" "where" "window"
          "with" "xmlattributes" "xmlconcat" "xmlelement" "xmlexists" "xmlforest" "xmlnamespaces" "xmlparse"
          "xmlpi" "xmlroot" "xmlserialize" "xmltable")
        do (setf (gethash name keywords) t)
        finally (return keywords))
  "Non-unreserved keywords from the pinned PostgreSQL parser keyword table.")

(defun catalog-display-identifier (name)
  "Render an identifier with PostgreSQL's minimal quoting rules."
  (if (and (plusp (length name))
           (find (char name 0) "abcdefghijklmnopqrstuvwxyz_")
           (every (lambda (character) (find character "abcdefghijklmnopqrstuvwxyz_0123456789")) name)
           (not (gethash name +sql-keywords-needing-identifier-quotes+)))
      name
      (catalog-sql-quote-ident name)))

(defun catalog-sql-literal (value)
  (with-output-to-string (stream)
    (write-char #\' stream)
    (loop for char across value
          do (when (char= char #\') (write-char #\' stream))
             (write-char char stream))
    (write-char #\' stream)))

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

(defun catalog-expression-type-sql (type typmod)
  "Render an expression type and its effective typmod for canonical replay."
  (case type
    (:date "date") (:time (if (minusp typmod) "time" (format nil "time(~d)" typmod)))
    (:timetz (format nil "time~a with time zone" (if (minusp typmod) "" (format nil "(~d)" typmod))))
    ((:timestamp :timestamptz)
     (format nil "timestamp~a~a" (if (minusp typmod) "" (format nil "(~d)" typmod))
             (if (eq type :timestamptz) " with time zone" "")))
    (:interval
     (multiple-value-bind (range precision) (sql-interval-typmod-components typmod)
       (if (and (not (minusp typmod)) (/= precision #xffff)
                (/= range #x7fff) (not (logbitp 12 range)))
           (format nil "\"interval\"(~d,~d)" range precision)
           (format nil "interval~a" (sql-interval-typmod-sql typmod)))))
    (:numeric (if (< typmod 4) "numeric"
                  (multiple-value-bind (precision scale) (sql-numeric-typmod-components typmod)
                    (format nil "numeric(~d,~d)" precision scale))))
    (:varchar (let ((length (sql-varchar-typmod-length typmod)))
                (if length (format nil "varchar(~d)" length) "varchar")))
    ((:varchar-array :bit-array :varbit-array :date-array :time-array :timetz-array :timestamp-array
                     :timestamptz-array :interval-array)
     (concatenate 'string (catalog-expression-type-sql (sql-array-element-type type) typmod) "[]"))
    (:bit (if (minusp typmod) "\"bit\"" (format nil "bit(~d)" typmod)))
    (:varbit (if (minusp typmod) "bit varying" (format nil "bit varying(~d)" typmod)))
    ((:int2 :int4 :int8 :float4 :float8 :bool :uuid :inet :text :json :jsonb :bytea :name
            :oid :oid-array :oid8 :regclass :regcollation :regcollation-array :pg-lsn :pg-lsn-array :xid :xid-array :xid8 :char :int2vector :text-array :name-array :bytea-array :json-array :jsonb-array :inet-array
      :bool-array :int2-array :int4-array :int8-array :uuid-array :xid8-array :oid8-array)
     (sql-type-display-name type))
    (otherwise (ereport "0A000" "cannot serialize stored expression type ~a" type))))

(defparameter +sql-catalog-pseudotypes+
  '((:unknown 705 "unknown" -2 #\c #\p)
    (:variadic-any 2276 "any" 4 #\i #\p)
    (:anyarray 2277 "anyarray" -1 #\d #\x)
    (:anyelement 2283 "anyelement" 4 #\i #\p)
    (:anynonarray 2776 "anynonarray" 4 #\i #\p)
    (:anycompatible 5077 "anycompatible" 4 #\i #\p)
    (:anycompatiblearray 5078 "anycompatiblearray" -1 #\d #\x)
    (:trigger 2279 "trigger" 4 #\i #\p)
    (:language-handler 2280 "language_handler" 4 #\i #\p)
    (:internal 2281 "internal" 8 #\d #\p)
    (:table-am-handler 269 "table_am_handler" 4 #\i #\p)
    (:index-am-handler 325 "index_am_handler" 4 #\i #\p))
  "Catalog identities for pseudotypes used in native signatures and index storage.")

(defun sql-type-catalog-category (type)
  "Return the pg_type.dat category for a supported type or signature type."
  (case type
    ((:int2vector :oidvector) #\A)
    (:bool #\B)
    ((:date :time :timetz :timestamp :timestamptz) #\D)
    (:inet #\I)
    ((:int2 :int4 :int8 :oid :oid8 :float4 :float8 :numeric) #\N)
    ((:any :variadic-any :anyarray :anyelement :anynonarray :anycompatible
      :anycompatiblearray :cstring :internal :trigger :language-handler :record :record-array
           :void :table-am-handler :index-am-handler) #\P)
    ((:name :text :varchar) #\S)
    (:interval #\T)
    ((:bit :varbit) #\V)
    (:unknown #\X)
    ((:char :pg-node-tree) #\Z)
    (otherwise
     (cond ((sql-array-element-type type) #\A)
           ((pg.sql-types::sql-oid-alias-type-p type) #\N)
           (t #\U)))))

(defun sql-type-catalog-preferred-p (type)
  "Return the pg_type.dat preference flag used within a type category."
  (case type
    ((:bool :text :oid :float8 :inet :timestamptz :interval :varbit) t)
    (otherwise nil)))

(defun sql-format-type-name (type typmod)
  "Render a supported type for inspection, using PostgreSQL's display spelling."
  (let ((element (sql-array-element-type type))
        (modified-p (and (integerp typmod) (>= typmod 0))))
    (cond
      (element (concatenate 'string (sql-format-type-name element typmod) "[]"))
      ((member type '(:any :variadic-any)) "\"any\"")
      ((third (assoc type +sql-catalog-pseudotypes+)))
      ((eq type :xid) "xid")
      ((eq type :bit)
       (cond (modified-p (format nil "bit(~d)" typmod))
             ((eq typmod +null+) "bit")
             (t "\"bit\"")))
      ((not modified-p) (sql-type-display-name type))
      ((eq type :varbit) (format nil "bit varying(~d)" typmod))
      ((eq type :varchar)
       (let ((length (sql-varchar-typmod-length typmod)))
         (if length (format nil "character varying(~d)" length) "character varying")))
      ((eq type :interval) (format nil "interval~a" (sql-interval-typmod-sql typmod)))
      ((eq type :numeric) (catalog-expression-type-sql type typmod))
      ((member type '(:time :timetz :timestamp :timestamptz))
       (format nil "~a(~d) ~a time zone"
               (if (member type '(:time :timetz)) "time" "timestamp")
               typmod (if (member type '(:timetz :timestamptz)) "with" "without")))
      (t (sql-type-display-name type)))))

(defun sql-catalog-pseudotype-display-name (oid)
  (let ((entry (find oid +sql-catalog-pseudotypes+ :key #'second)))
    (when entry (sql-format-type-name (first entry) +null+))))

(defun sql-format-type (oid typmod)
  (cond ((eq oid +null+) +null+)
        ((zerop oid) "-")
        (t (let ((type (or (sql-type-from-oid oid)
                           (first (find oid +sql-catalog-pseudotypes+ :key #'second)))))
             (if type (sql-format-type-name type typmod) (or (sql-named-row-type-output oid) "???"))))))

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
                                 (not (view-native-call-resolves-to-p oid visible-name arguments))))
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

(defun catalog-column-definition-sql (column)
  (with-output-to-string (stream)
    (format stream "~a ~a"
            (catalog-sql-quote-ident (pg-column-name column))
            (let ((type (pg-column-type column))
                  (typmod (pg-column-typmod column)))
              (case type
                (:timestamp
                 (concatenate 'string (catalog-expression-type-sql type typmod) " without time zone"))
                ((:bool :uuid :date :interval :timetz :timestamptz :time :float4 :float8 :int2 :int4 :int8
                  :numeric :text :name :json :jsonb :inet :bytea :bytea-array :json-array :jsonb-array :inet-array :varchar :bit :varbit :bit-array :varbit-array
                  :bool-array :int2-array :int4-array :int8-array :text-array :varchar-array :name-array :uuid-array
                  :oid :oid-array :xid :xid-array :oid8 :oid8-array :xid8 :xid8-array :pg-lsn :pg-lsn-array :regcollation :regcollation-array)
                 (catalog-expression-type-sql type typmod))
                (otherwise (error "cannot publish unsupported type ~a" type)))))
    (when (pg-column-collation-oid column)
      (format stream " COLLATE pg_catalog.~a"
              (sql-collation-display-name (pg-column-collation-oid column))))
    (when (pg-column-notnull column)
      (let ((name (getf (pg-column-not-null-constraint column) :name)))
        (when name (format stream " CONSTRAINT ~a" (catalog-sql-quote-ident name))))
      (write-string " NOT NULL" stream))
    ;; The destination assigns its own relation OIDs. Replay a bound regclass
    ;; constant by name even if the original spelling was a numeric OID.
    (let* ((expression (pg-column-default-expression column))
           (default (if (and expression
                             (some-local-plan-expression
                              (lambda (node walk)
                                (declare (ignore walk))
                                (and (eq (first node) :const)
                                     (eq (expr-type node) :regclass)))
                              expression))
                        (catalog-canonical-expression-sql expression)
                        (catalog-column-default-display-sql column))))
      (when default (format stream " DEFAULT ~a" default)))))

(defun catalog-table-constraint-sql (index table &key definition-only-p)
  (let ((columns (mapcar (lambda (attnum)
                           (catalog-index-key-sql attnum table definition-only-p))
                         (pg-index-columns index))))
    (format nil "~@[CONSTRAINT ~a ~]~a~a (~{~a~^, ~})~@[ INCLUDE (~{~a~^, ~})~]"
            (unless definition-only-p (catalog-sql-quote-ident (pg-index-name index)))
            (if (pg-index-primary-p index) "PRIMARY KEY" "UNIQUE")
            (if (and (pg-index-nulls-not-distinct-p index)
                     (not (pg-index-primary-p index)))
                " NULLS NOT DISTINCT" "")
            columns
            (mapcar (lambda (attnum) (catalog-index-key-sql attnum table definition-only-p))
                    (pg-index-include-columns index)))))

(defun catalog-check-expression-attnums (expression)
  "Return referenced columns in first occurrence order, as in StoreRelCheck."
  (let ((columns nil))
    (some-local-plan-expression
     (lambda (node walk)
       (declare (ignore walk))
       (when (eq (first node) :col)
         (pushnew (second node) columns))
       nil)
     expression)
    (nreverse columns)))

(defun catalog-check-expression-sql (check table &key (display-p nil) pretty)
  (labels ((contains-json-predicate-p (node)
             (and (consp node)
                  (or (eq (car node) :is-json)
                      (contains-json-predicate-p (car node))
                      (contains-json-predicate-p (cdr node))))))
    (let* ((expression (getf check :expression))
           (json-predicate-p (contains-json-predicate-p expression)))
      (if (or json-predicate-p (catalog-temporal-constant-p expression))
          (if (and display-p json-predicate-p)
              (catalog-display-expression-sql expression table pretty)
              (catalog-canonical-expression-sql expression table))
          (getf check :sql)))))

(defparameter +toast-autovacuum-option-keys+
  '((:autovacuum_enabled . :toast.autovacuum_enabled)
    (:autovacuum_freeze_max_age . :toast.autovacuum_freeze_max_age)
    (:autovacuum_vacuum_threshold . :toast.autovacuum_vacuum_threshold)
    (:autovacuum_vacuum_max_threshold . :toast.autovacuum_vacuum_max_threshold)
    (:autovacuum_vacuum_insert_threshold . :toast.autovacuum_vacuum_insert_threshold)
    (:autovacuum_vacuum_scale_factor . :toast.autovacuum_vacuum_scale_factor)
    (:autovacuum_vacuum_insert_scale_factor . :toast.autovacuum_vacuum_insert_scale_factor))
  "Map heap option names to their explicit TOAST overrides.")

(defparameter +autovacuum-table-option-keys+
  (append (mapcar #'car +toast-autovacuum-option-keys+)
          '(:autovacuum_analyze_threshold :autovacuum_analyze_scale_factor))
  "Only heap relations have columns to analyze.")

(defun valid-autovacuum-option-value-p (key value)
  "Check a typed reloption from SQL or logical replay. KEY is the heap spelling."
  (case key
    (:autovacuum_enabled (typep value 'boolean))
    (:autovacuum_freeze_max_age (typep value '(integer 100000 2000000000)))
    ((:autovacuum_analyze_threshold :autovacuum_vacuum_threshold)
     (typep value '(integer 0 2147483647)))
    ((:autovacuum_vacuum_max_threshold :autovacuum_vacuum_insert_threshold)
     (typep value '(integer -1 2147483647)))
    ((:autovacuum_analyze_scale_factor :autovacuum_vacuum_scale_factor :autovacuum_vacuum_insert_scale_factor)
     (and (floatp value) (not (sb-ext:float-nan-p value)) (<= 0 value 100)))))

(defun catalog-effective-autovacuum-option (options key toast-p default)
  "Read KEY, preferring explicit TOAST and heap values over DEFAULT.
An explicitly disabled autovacuum option is represented by NIL."
  (let ((heap-value (getf options key default))
        (toast-key (and toast-p (cdr (assoc key +toast-autovacuum-option-keys+)))))
    (if toast-key (getf options toast-key heap-value) heap-value)))

(defun catalog-autovacuum-option-text (key value)
  "Render a stored policy value in SQL reloption syntax."
  (cond ((member key '(:autovacuum_enabled :toast.autovacuum_enabled)) (if value "true" "false"))
        ((floatp value) (format nil "~f" value))
        (t (princ-to-string value))))

(defun catalog-table-definition-sql (table &optional database)
  (let* ((checks (sort (copy-list (pg-class-checks table)) #'string< :key (lambda (check) (getf check :name))))
         (constraints (mapcar (lambda (index) (catalog-table-constraint-sql index table))
                              (sort (remove-if-not #'pg-index-constraint-p (table-indexes table database))
                                    #'string< :key #'pg-index-name)))
         (name (catalog-sql-quote-ident (pg-class-name table)))
         (definitions (append (loop for column across (pg-class-columns table)
                                    unless (pg-column-dropped-p column)
                                      collect (catalog-column-definition-sql column))
                              constraints
                              (loop for check in checks when (getf check :validated)
                                    collect (format nil "CONSTRAINT ~a CHECK (~a)"
                                                    (catalog-sql-quote-ident (getf check :name))
                                                    (catalog-check-expression-sql check table))))))
    (with-output-to-string (stream)
      (format stream "CREATE TABLE ~a (~{~a~^, ~})" name definitions)
      (when (pg-class-autovacuum-options table)
        (format stream " WITH (~{~a = ~a~^, ~})"
                (loop with options = (pg-class-autovacuum-options table)
                      for key in (sort (loop for (key) on options by #'cddr collect key) #'string<)
                      for value = (getf options key)
                      append (list (string-downcase key)
                                   (catalog-autovacuum-option-text key value)))))
      ;; CREATE TABLE cannot mark checks NOT VALID. Preserve their state with
      ;; separate ALTERs while the bootstrap target is still empty.
      (dolist (check checks)
        (unless (getf check :validated)
          (format stream "; ALTER TABLE ~a ADD CONSTRAINT ~a CHECK (~a) NOT VALID"
                  name (catalog-sql-quote-ident (getf check :name)) (catalog-check-expression-sql check table))))
      (loop for column across (pg-class-columns table)
            for storage = (pg-column-effective-storage column)
            unless (or (pg-column-dropped-p column)
                       (char= storage (sql-type-storage-code (pg-column-type column))))
              do (format stream "; ALTER TABLE ~a ALTER COLUMN ~a SET STORAGE ~a"
                         name (catalog-sql-quote-ident (pg-column-name column))
                         (case storage (#\p "PLAIN") (#\e "EXTERNAL")
                               (#\x "EXTENDED") (#\m "MAIN")))))))

(defun catalog-index-key-sql (key table &optional display-p pretty)
  (if (integerp key)
      (funcall (if display-p #'catalog-display-identifier #'catalog-sql-quote-ident)
               (pg-column-name (aref (pg-class-columns table) (1- key))))
      (let ((sql (if display-p
                     (catalog-display-expression-sql key table pretty)
                     (catalog-canonical-expression-sql key table))))
        (if (and display-p (member (first key) '(:func :array-length :coalesce :nullif)))
            sql
            (format nil "(~a)" sql)))))

(defun catalog-display-expression-sql (expression table pretty)
  "Render expression SQL for catalog inspection without changing its replay text."
  (catalog-index-expression-content
   expression
   (catalog-canonical-expression-sql expression table nil nil nil nil
                                     (if pretty :pretty-index :index))
   pretty))

(defun catalog-standalone-index-definition-sql (index table &key display-p qualify-p pretty)
  "Spell out the operator class in bootstrap DDL. As in ruleutils.c,
the display form omits a default class and quotes option values."
  (let ((identifier (if display-p #'catalog-display-identifier #'catalog-sql-quote-ident))
        (class (index-opclass-name index (not display-p)))
        (pages (pg-index-pages-per-range index)))
    (format nil "CREATE ~aINDEX ~a~a ON ~a~a~a (~{~a~^, ~})~@[ INCLUDE (~{~a~^, ~})~]~a~@[ WHERE ~a~]"
            (if (pg-index-unique-p index) "UNIQUE " "")
            (if display-p "" "IF NOT EXISTS ")
            (funcall identifier (pg-index-name index))
            (if qualify-p "public." "")
            (funcall identifier (pg-class-name table))
            (if (or display-p (not (btree-index-p index)))
                (format nil " USING ~(~a~)" (pg-index-method index)) "")
            (mapcar (lambda (key)
                      (let ((sql (catalog-index-key-sql key table display-p pretty)))
                        (if class
                            (format nil "~a ~a" sql class)
                            sql)))
                    (index-key-specifications index))
            (mapcar (lambda (attnum) (catalog-index-key-sql attnum table display-p pretty))
                    (pg-index-include-columns index))
            (cond (pages
                   (format nil (if display-p " WITH (pages_per_range='~d')" " WITH (pages_per_range=~d)") pages))
                  ((and (pg-index-unique-p index) (pg-index-nulls-not-distinct-p index))
                   " NULLS NOT DISTINCT")
                  (t ""))
            (when (pg-index-predicate index)
              (if display-p
                  (catalog-display-expression-sql (pg-index-predicate index) table pretty)
                  (catalog-canonical-expression-sql (pg-index-predicate index) table))))))

(defun catalog-sequence-definition-sql (sequence)
  (format nil "CREATE SEQUENCE IF NOT EXISTS ~a INCREMENT BY ~d MINVALUE ~d MAXVALUE ~d START WITH ~d"
          (catalog-sql-quote-ident (pg-sequence-name sequence))
          (pg-sequence-increment sequence)
          (pg-sequence-min-value sequence)
          (pg-sequence-max-value sequence)
          (pg-sequence-start-value sequence)))

(defun catalog-sequence-state-data (sequence)
  (list :name (pg-sequence-name sequence)
        :oid (pg-sequence-oid sequence)
        :start (pg-sequence-start-value sequence)
        :increment (pg-sequence-increment sequence)
        :min (pg-sequence-min-value sequence)
        :max (pg-sequence-max-value sequence)
        :last (pg-sequence-last-value sequence)
        :called (pg-sequence-called-p sequence)))

(defun catalog-sequence-bootstrap-entry (sequence)
  (list :definition (catalog-sequence-definition-sql sequence)
        :state (catalog-sequence-state-data sequence)))

(defun catalog-sequence-bootstrap-snapshot (db)
  "Copy sequence definitions and state while the caller holds *WRITE-LOCK*."
  (sort (loop for sequence being the hash-values of (database-sequences db)
              collect (catalog-sequence-bootstrap-entry sequence))
        #'string< :key (lambda (entry) (getf (getf entry :state) :name))))

(defun catalog-replication-bootstrap-data (db &optional snapshot require-replayable-p)
  "Return supported schema and sequence state for the imported base snapshot.

Only table columns backed by the implemented int4/int8/varchar types, btree
indexes, and integer sequences are serialized, matching catalog SQL helpers and
the feature boundary in pg_dump.c's schema/data phases. Standalone index entries
carry their owning table, as pg_index.indrelid does in PostgreSQL's catalog.
REQUIRE-REPLAYABLE-P checks the exported snapshot for expressions that need
user-defined routines, which the logical bootstrap cannot restore."
  (when require-replayable-p
    (require-unpartitioned-database db "logical bootstrap"))
  (let ((tables (sort (loop for table being the hash-values of
                                                            (database-tables db)
                            unless (pg-class-view-definition table)
                              collect table)
                      #'string< :key #'pg-class-name))
        (sequences
          (if (and snapshot
                   (snapshot-sequence-state-captured-p snapshot)
                   (= (snapshot-sequence-database-oid snapshot)
                      (database-oid db)))
              (snapshot-sequence-states snapshot)
              (catalog-sequence-bootstrap-snapshot db))))
    (list :database-oid (database-oid db)
          :tables
          (mapcar (lambda (table)
                    (when (and require-replayable-p
                               (or (loop for column across (pg-class-columns table)
                                           thereis (and (not (pg-column-dropped-p column))
                                                        (catalog-expression-uses-routine-p
                                                         (pg-column-default-expression column))))
                                   (some (lambda (check)
                                           (catalog-expression-uses-routine-p
                                            (getf check :expression)))
                                         (pg-class-checks table))))
                      (ereport "0A000"
                               (format nil "logical bootstrap cannot export table ~S with a routine-backed default or CHECK constraint"
                                       (pg-class-name table))))
                    (list :name (pg-class-name table)
                          :sql (concatenate
                                'string "CREATE TABLE IF NOT EXISTS "
                                (subseq (catalog-table-definition-sql table db)
                                        (length "CREATE TABLE ")))))
                  tables)
          :indexes
          (loop for table in tables
                append (loop for index in (sort (table-indexes table db)
                                                #'string<
                                                :key #'pg-index-name)
                             when (and (pg-index-logical-visible-p index)
                                       (not (pg-index-constraint-p index)))
                               collect
                             ;; pg_index.indrelid records index ownership;
                             ;; preserve that relation before schema filtering.
                               (progn
                                 (when require-replayable-p
                                   (map-index-expression-routine-oids
                                    (lambda (oid)
                                      (declare (ignore oid))
                                      (ereport "0A000" "logical bootstrap cannot export routine-backed index ~s"
                                               (pg-index-name index)))
                                    index))
                                 (list :table-name (pg-class-name table)
                                       :name (pg-index-name index)
                                       :sql (catalog-standalone-index-definition-sql index table)))))
          :sequences sequences)))

(defun publication-definition-data (publication db)
  (list :database-oid (database-oid db)
        :name (pg-publication-name publication)
        :all-tables (pg-publication-all-tables-p publication)
        :generation (pg-publication-generation publication)
        :publish-actions (copy-list (pg-publication-publish-actions publication))
        :tables (if (pg-publication-all-tables-p publication)
                    (mapcar (lambda (name)
                              (list :name name
                                    :table-oid
                                    (pg-class-oid (gethash name
                                                           (database-tables db)))
                                    :filter nil))
                            (publication-selected-table-names publication db))
                    (copy-tree (pg-publication-tables publication)))
        :sequences
        (loop for name in (publication-sequence-names publication db)
              for sequence = (gethash name (database-sequences db))
              when sequence
                collect (list :name name
                              :oid (pg-sequence-oid sequence)
                              :start (pg-sequence-start-value sequence)
                              :increment (pg-sequence-increment sequence)
                              :last (pg-sequence-last-value sequence)
                              :called (pg-sequence-called-p sequence)))))

(defun write-catalog-readable-data (data stream)
  "Print catalog data using the existing readable S-expression format."
  (with-standard-io-syntax
    (let ((*print-readably* t) (*print-pretty* nil))
      (prin1 data stream))))

(defun catalog-readable-data-string (data)
  (with-output-to-string (stream)
    (write-catalog-readable-data data stream)))
