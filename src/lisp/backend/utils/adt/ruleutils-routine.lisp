;;;; Describe stored and native routines for the SQL catalog.

(in-package #:pg)

(defun render-stored-sql-routine-body (routine)
  "Render bound SQL statements using currently visible catalog names."
  (let* ((body (pg-routine-sql-body routine))
         (syntax (pg-sql-routine-body-syntax body))
         (*sql-routine-parse-context* routine)
         (*query-parameter-types* (coerce (pg-routine-argument-types routine) 'vector))
         (*view-definition-outer-scopes* nil)
         (*view-source-bindings* nil)
         (*view-routine-bindings* nil)
         (*rendering-bound-view-p* t)
         (*persistent-expression-context* :sql-routine-body)
         (*select-cte-environment* nil)
         (*select-outer-scope* nil))
    (labels ((render-scalar (target)
               (let ((*catalog-routine-parameter-names* (pg-routine-argument-names routine)))
                 (catalog-canonical-expression-sql
                  (getf target :expr) nil nil nil nil nil :ordinary-view)))
             (render-statement (statement)
               (when (scalar-routine-dml-executor statement)
                 (return-from render-statement (render-stored-sql-routine-dml routine statement)))
               (let* ((return-p (eq (getf statement :type) :return))
                      (query (if return-p (getf statement :query) statement))
                      (prepared (prepare-select-internal query))
                      (targets (getf prepared :targets)))
                 (cond
                   (return-p
                    (let ((*catalog-routine-parameter-names* (pg-routine-argument-names routine)))
                      (format nil "RETURN ~a"
                              (if (or (getf prepared :aggregate-p) (getf prepared :windows))
                                  (render-view-select-body prepared nil nil (getf (first targets) :expr))
                                  (render-scalar (first targets))))))
                   ((and (null (getf prepared :relations))
                         (not (getf prepared :aggregate-p))
                         (null (getf prepared :windows))
                         (= (length targets) 1)
                         (loop for (key value) on query by #'cddr
                               always (or (null value) (member key '(:type :targets))))
                         (not (getf (first (getf query :targets)) :alias))
                         (not (getf prepared :set-functions)))
                    (let* ((target (first targets))
                           (raw (getf (first (getf query :targets)) :expr))
                           (name (when (eq (first raw) :parameter)
                                   (getf (cddr raw) :routine-argument-name))))
                      (format nil "SELECT ~a~@[ AS ~a~]" (render-scalar target)
                              (when name (catalog-display-identifier name)))))
                   (t (or (render-view-query-body prepared
                                                  (mapcar (lambda (target) (getf target :name)) targets))
                          (ereport "0A000" "cannot deparse stored SQL routine ~a"
                                   (pg-routine-name routine))))))))
      (ecase (first syntax)
        (:return (render-statement (first (second syntax))))
        (:atomic
         (with-output-to-string (stream)
           (write-line "BEGIN ATOMIC" stream)
           (dolist (statement (second syntax))
             (format stream " ~a;~%" (render-statement statement)))
           (write-string "END" stream)))))))

(defun sql-routine-default-display (raw type)
  "Render an argument default in catalog SQL without executing its expression."
  (let* ((input (analyze-routine-argument-default raw))
         (expression
           (cond ((and (eq (first input) :cast)
                       (getf (cddr input) :routine-assignment-p))
                  (second input))
                 ((and (eq (first input) :const) (eq (expr-type input) :int4)
                       (member type '(:int8 :numeric)))
                  input)
                 (t (coerce-common-expression input type)))))
    (catalog-canonical-expression-sql expression nil nil nil nil nil :ordinary-view)))

(defun sql-get-function-arg-default (oid position)
  "Render the default for a one-based argument position without evaluating it."
  (when (plusp position)
    (multiple-value-bind (routine metadata) (sql-routine-by-oid oid)
      (when (and (pg-routine-p routine) (pg-routine-parameter-modes routine))
        (destructuring-bind (&optional name type mode default)
            (nth (1- position) (procedure-parameter-declarations routine))
          (declare (ignore name mode))
          (return-from sql-get-function-arg-default
            (if default (sql-routine-default-display default type) +null+))))
      (multiple-value-bind (types defaults)
          (etypecase routine
            (null (values nil nil))
            (scalar-builtin (values (second metadata) (tenth metadata)))
            (pg-routine (values (pg-routine-argument-types routine)
                                (pg-routine-argument-defaults routine))))
        (let ((default (nth (1- position) defaults))
              (type (nth (1- position) types)))
          (when (and default type)
            (return-from sql-get-function-arg-default
              (sql-routine-default-display default type)))))))
  +null+)

(defun sql-routine-default-list-sql (types defaults)
  "Render the catalog expression list without evaluating any default."
  (if (some #'identity defaults)
      (format nil "~{~a~^, ~}"
              (loop for type in types for default in defaults
                    when default collect (sql-routine-default-display default type)))
      +null+))

(defun sql-routine-default-catalog-expression (expression)
  "Recognize a default list from the transaction-visible routine catalog."
  (catalog-map-visible-relations
   (lambda (signature routine)
     (declare (ignore signature))
     (when (equal expression
                  (sql-routine-default-list-sql (pg-routine-argument-types routine)
                                                (pg-routine-argument-defaults routine)))
       (return-from sql-routine-default-catalog-expression expression)))
   (current-database) :routine)
  (loop for metadata in +native-procedure-metadata+
        for defaults = (tenth metadata)
        when (and defaults (sql-native-procedure-by-oid (third metadata))
                  (equal expression (sql-routine-default-list-sql (second metadata) defaults)))
          return expression
        finally (return +null+)))

(defun sql-routine-arguments-sql (routine metadata include-defaults-p)
  "Render routine inputs, OUT declarations and optionally the recorded defaults."
  (flet ((render (types names defaults &optional fields variadic-array-p)
           (if (and (null (rest types)) (null (first defaults))
                    (null fields) (not variadic-array-p))
               (if types (sql-routine-argument-declaration (first names) (first types)) "")
               (format nil "~{~a~^, ~}"
                       (append
                        (loop for tail on types
                              for type = (first tail)
                              for name = (pop names)
                              for default = (pop defaults)
                              for declaration = (sql-routine-argument-declaration name type)
                              when (and variadic-array-p (null (rest tail)))
                                do (setf declaration (concatenate 'string "VARIADIC " declaration))
                              collect (if default
                                          (format nil "~a DEFAULT ~a" declaration
                                                  (sql-routine-default-display default type))
                                          declaration))
                        (loop for (name type) in fields
                              collect (format nil "OUT ~a" (sql-routine-argument-declaration name type))))))))
    (typecase routine
      (scalar-builtin
       (render (second metadata) (sixth metadata)
               (when include-defaults-p (tenth metadata))
               (native-builtin-output-fields routine)
               (scalar-builtin-catalog-variadic-element-type routine)))
      (pg-routine
       (if (or (pg-routine-procedure-p routine) (pg-routine-parameter-modes routine))
           (format nil "~{~a~^, ~}"
                   (loop for (name type mode default) in (procedure-parameter-declarations routine)
                         collect (format nil "~@[~a ~]~a~@[ DEFAULT ~a~]"
                                         (ecase mode (:in (when (pg-routine-procedure-p routine) "IN"))
                                                (:out "OUT") (:inout "INOUT") (:variadic "VARIADIC"))
                                         (sql-routine-argument-declaration name type)
                                         (when (and default include-defaults-p)
                                           (sql-routine-default-display default type)))))
           (render (pg-routine-argument-types routine) (pg-routine-argument-names routine)
                   (when include-defaults-p (pg-routine-argument-defaults routine)))))
      (otherwise +null+))))

(defun sql-function-argument-list (oid include-defaults-p)
  (multiple-value-bind (routine metadata) (sql-routine-by-oid oid)
    (sql-routine-arguments-sql routine metadata include-defaults-p)))

(defun sql-get-function-identity-arguments (oid)
  (sql-function-argument-list oid nil))

(defun sql-get-function-arguments (oid)
  (sql-function-argument-list oid t))

(defun sql-routine-result-sql (routine metadata)
  "Deparse the return declaration of a stored or catalogued native routine."
  (typecase routine
    (scalar-builtin
     (format nil "~a~a" (if (ninth metadata) "SETOF " "")
             (sql-format-type-name (if (scalar-builtin-record-fields routine)
                                       :record
                                       (scalar-builtin-result-type routine))
                                   +null+)))
    (pg-routine
     (let ((fields (pg-routine-result-fields routine)))
       (when (pg-routine-procedure-p routine)
         (return-from sql-routine-result-sql +null+))
       (if (and fields (not (pg-routine-declared-outputs-p routine)))
           (format nil "TABLE(~{~a~^, ~})"
                   (loop for (name type) in fields
                         collect (sql-routine-argument-declaration name type)))
           (format nil "~a~a" (if (pg-routine-returns-set-p routine) "SETOF " "")
                   (if (pg-routine-result-row-type-oid routine)
                       (sql-named-row-type-output (pg-routine-result-row-type-oid routine))
                       (sql-format-type-name (pg-routine-result-type routine) +null+))))))
    (otherwise +null+)))

(defun sql-get-function-result (oid)
  (multiple-value-bind (routine metadata) (sql-routine-by-oid oid)
    (sql-routine-result-sql routine metadata)))

(defun sql-native-function-definition-options (routine metadata)
  "Render nondefault pg_proc options for a native routine."
  (destructuring-bind (name types oid source &optional parallel names language
                                               cost rows defaults leakproof-p kind)
      metadata
    (declare (ignore name types source names defaults))
    (let ((cost (or cost 1.0f0))
          (support (loop for (nil name nil . routines) in +native-planner-support+
                         when (member oid routines) return name)))
      (remove nil
              (list (when (eql kind #\w) "WINDOW")
                    (case (scalar-builtin-volatility routine)
                      (:immutable "IMMUTABLE") (:stable "STABLE"))
                    (case (or parallel #\s)
                      (#\s "PARALLEL SAFE") (#\r "PARALLEL RESTRICTED"))
                    (when (or (scalar-builtin-strict-p routine)
                              (scalar-builtin-rewind-file-grant routine))
                      "STRICT")
                    (when leakproof-p "LEAKPROOF")
                    (when (/= cost (if (eq language :sql) 100 1))
                      (format nil "COST ~a" (sql-float-output cost :float4 0)))
                    (when (and rows (plusp rows) (/= rows 1000))
                      (format nil "ROWS ~a" (sql-float-output rows :float4 0)))
                    (when support (format nil "SUPPORT ~a" (catalog-display-identifier support))))))))

(defparameter +native-function-deparsed-bodies+
  '((1810 "RETURN (~aoctet_length($1) * 8)" ("octet_length" :bytea))
    (1811 "RETURN (~aoctet_length($1) * 8)" ("octet_length" :text))
    (1812 "RETURN ~alength($1)" ("length" :bit))
    (2631 "RETURN ($2 + $1)")
    (5023 "RETURN ($2 + $1)")
    (1741 "RETURN ~alog((10)::numeric, $1)" ("log" :numeric :numeric))
    (1481 "RETURN ~alog((10)::numeric, $1)" ("log" :numeric :numeric))
    (1708 "RETURN ~around($1, 0)" ("round" :numeric :int4))
    (1710 "RETURN ~atrunc($1, 0)" ("trunc" :numeric :int4))
    (2074 "RETURN ~a\"substring\"($1, ~asimilar_to_escape($2, $3))" ("substring" :text :text) ("similar_to_escape" :text :text))
    (2325 "RETURN ~apg_relation_size($1, 'main'::text)" ("pg_relation_size" :regclass :text))
    (1215 "BEGIN ATOMIC
 SELECT pg_description.description
    FROM ~apg_description
   WHERE ((pg_description.objoid = $1) AND (pg_description.classoid = ( SELECT pg_class.oid
            FROM ~apg_class
           WHERE ((pg_class.relname = $2) AND (pg_class.relnamespace = ('pg_catalog'::regnamespace)::oid)))) AND (pg_description.objsubid = 0));
END" "pg_description" "pg_class")
    (1216 "BEGIN ATOMIC
 SELECT pg_description.description
    FROM ~apg_description
   WHERE ((pg_description.objoid = $1) AND (pg_description.classoid = ('~apg_class'::regclass)::oid) AND (pg_description.objsubid = $2));
END" "pg_description" "pg_class")
    (1993 "BEGIN ATOMIC
 SELECT pg_shdescription.description
    FROM ~apg_shdescription
   WHERE ((pg_shdescription.objoid = $1) AND (pg_shdescription.classoid = ( SELECT pg_class.oid
            FROM ~apg_class
           WHERE ((pg_class.relname = $2) AND (pg_class.relnamespace = ('pg_catalog'::regnamespace)::oid)))));
END" "pg_shdescription" "pg_class"))
  "Canonical bodies and ordered catalog references from system_functions.sql.
A string reference names a relation. A list names a routine and its input types.
These OIDs execute Lisp builtins, so there is no SQL AST for the deparser.")

(setf +native-function-deparsed-bodies+
      (append +native-function-deparsed-bodies+
              (loop for (type . oids) in +sql-overlaps-duration-signatures+
                    append (loop for oid in oids
                                 for (nil first-end nil second-end) in (sql-overlaps-duration-arguments type)
                                 collect (list oid
                                               (format nil "RETURN (($1, ~a) OVERLAPS ($3, ~a))"
                                                       (if (eq first-end :interval) "($1 + $2)" "$2")
                                                       (if (eq second-end :interval) "($3 + $4)" "$4")))))))

(defun sql-native-body-routine-shadow-p (name &rest input-types)
  "Check public candidates matching the native call, including omitted defaults."
  (let ((*use-portal-routine-catalog* nil))
    (some (lambda (routine)
            (loop for supplied in input-types
                  for declared in (pg-routine-argument-types routine)
                  always (eq supplied declared)))
          (stored-routine-candidates name "public" (length input-types)))))

(defun sql-native-function-deparsed-body (oid &optional (qualify-p t))
  "Render the body, qualifying shadowed catalog references when QUALIFY-P is true."
  (let ((entry (assoc oid +native-function-deparsed-bodies+)))
    (when entry
      (destructuring-bind (body &rest references) (rest entry)
        (let ((prefixes
                (if (and qualify-p references
                         (string= (first (effective-sql-search-path)) "public"))
                    (with-write-lock
                      (loop for reference in references
                            collect
                            (if (etypecase reference
                                  (string (sql-public-relation-oid reference (current-database)))
                                  (cons (apply #'sql-native-body-routine-shadow-p reference)))
                                "pg_catalog."
                                "")))
                    (make-list (length references) :initial-element ""))))
          (apply #'format nil body prefixes))))))

(defun sql-native-routine-catalog-body-p (expression)
  "Recognize the canonical SQL representation of an admitted query body."
  (and (stringp expression)
       (plusp (length expression))
       (member (char expression 0) '(#\R #\B))
       (loop for (oid) in +native-function-deparsed-bodies+
               thereis (equal expression (sql-native-function-deparsed-body oid nil)))))

(defun sql-routine-estimate-literal (value)
  "Render an estimate as a numeric literal even when it overflowed to infinity."
  (if (sb-ext:float-infinity-p value) "1e100" (sql-float-output value :float4 0)))

(defun sql-get-function-sqlbody (oid)
  "Return the deparsed SQL-standard body of a routine, when available."
  (multiple-value-bind (routine metadata) (sql-routine-by-oid oid)
    (declare (ignore metadata))
    (or (etypecase routine
          (null nil)
          (scalar-builtin (sql-native-function-deparsed-body oid))
          (pg-routine (when (pg-routine-sql-body routine)
                        (render-stored-sql-routine-body routine))))
        +null+)))

(defun sql-get-functiondef (oid)
  "Render a function definition from one catalog descriptor."
  (multiple-value-bind (routine metadata) (sql-routine-by-oid oid)
    (unless routine (return-from sql-get-functiondef +null+))
    (multiple-value-bind (schema name language source options parsed-body)
        (etypecase routine
          (pg-routine
           (values (pg-routine-schema routine) (pg-routine-name routine)
                   (string-downcase (symbol-name (pg-routine-language routine)))
                   (pg-routine-source routine)
                   (remove nil (list (case (pg-routine-volatility routine)
                                       (:immutable "IMMUTABLE") (:stable "STABLE"))
                                     (case (pg-routine-parallel routine)
                                       (:safe "PARALLEL SAFE")
                                       (:restricted "PARALLEL RESTRICTED"))
                                     (when (pg-routine-strict-p routine) "STRICT")
                                     (when (pg-routine-leakproof-p routine) "LEAKPROOF")
                                     (let ((cost (pg-routine-effective-cost routine)))
                                       (unless (= cost 100)
                                         (format nil "COST ~a" (sql-routine-estimate-literal cost))))
                                     (let ((rows (pg-routine-effective-rows routine)))
                                       (when (and (plusp rows) (/= rows 1000))
                                         (format nil "ROWS ~a" (sql-routine-estimate-literal rows))))))
                   (when (pg-routine-sql-body routine)
                     (render-stored-sql-routine-body routine))))
          (scalar-builtin
           (let* ((name (sql-native-routine-visible-name oid (first metadata)))
                  (language (or (seventh metadata) :internal))
                  (body (sql-native-function-deparsed-body oid)))
             (when (eql (nth 11 metadata) #\a)
               (ereport "42809" "\"~a\" is an aggregate function" name))
             (unless (or (eq language :internal) body)
               (ereport "0A000" "definition of native function ~a is not available" name))
             (values (sql-regnamespace-output (sql-native-routine-namespace-oid oid))
                     name (string-downcase (symbol-name language))
                     (fourth metadata) (sql-native-function-definition-options routine metadata)
                     body))))
      (with-output-to-string (stream)
        (let ((procedure-p (and (pg-routine-p routine) (pg-routine-procedure-p routine))))
          (format stream "CREATE OR REPLACE ~:[FUNCTION~;PROCEDURE~] ~a.~a(~a)~%"
                  procedure-p (catalog-display-identifier schema) (catalog-display-identifier name)
                  (sql-routine-arguments-sql routine metadata t))
          (unless procedure-p
            (format stream " RETURNS ~a~%" (sql-routine-result-sql routine metadata))))
        (format stream " LANGUAGE ~a~%" language)
        (when options (format stream "~{ ~a~}~%" options))
        (if parsed-body
            (write-line parsed-body stream)
            ;; C extends the tag even if the source only contains its prefix.
            (let* ((prefix (loop for tag = (if (and (pg-routine-p routine) (pg-routine-procedure-p routine))
                                               "$procedure" "$function")
                                   then (concatenate 'string tag "x")
                                 until (not (search tag source)) finally (return tag)))
                   (delimiter (concatenate 'string prefix "$")))
              (format stream "AS ~a~a~a~%" delimiter source delimiter)))))))

(defun sql-function-is-visible (oid)
  "Return whether OID wins lookup for its exact signature on the current path."
  (with-write-lock
    (multiple-value-bind (name types) (sql-routine-identity-by-oid oid)
      (if name
          (eql oid (first (sql-regproc-candidates name (effective-sql-search-path) types)))
          +null+))))
