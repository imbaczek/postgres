;;;; exec_routine_ddl.lisp -- Routine definitions, invocation, and staged routine DDL.

(in-package #:pg)

(defun check-routine-catalog-schema-write (schema)
  ;; pg_catalog has no supported CREATE grants outside the administrator role.
  (when (and (string= schema "pg_catalog") (not (nth-value 1 (sql-current-role-identity))))
    (ereport "42501" "permission denied for schema pg_catalog")))

(defun routine-ddl-schema (reference)
  "Resolve the explicit or search-path creation namespace for a stored routine."
  (let ((schema (if (sql-relation-name-p reference)
                    (sql-relation-name-schema reference)
                    (first (explicit-sql-search-path)))))
    (unless schema
      (ereport "3F000" "no schema has been selected to create in"))
    (unless (sql-namespace-oid schema)
      (ereport "3F000" "schema ~s does not exist" schema))
    (unless (member schema '("public" "pg_catalog") :test #'string=)
      (ereport "0A000" "routine creation in schema ~s is not supported" schema))
    (check-routine-catalog-schema-write schema)
    schema))

(defun check-routine-owner (routine)
  (unless (or (string= (current-user-name) (pg-routine-owner routine))
              (nth-value 1 (sql-current-role-identity)))
    (ereport "42501" "must be owner of function ~a" (pg-routine-name routine))))

(defun prepare-routine-argument-defaults (parameters)
  "Validate parameter declarations and bind defaults in the defining session."
  (let ((names (make-hash-table :test #'equal))
        (has-defaults-p nil))
    (loop for (name type default) in parameters
          do (when name
               (when (gethash name names)
                 (ereport "42P13" "parameter name \"~a\" used more than once" name))
               (setf (gethash name names) t))
          collect (cond (default
                         (setf has-defaults-p t)
                         (let ((*query-parameter-types* nil)
                               (*sql-routine-parse-context* nil)
                               (*persistent-expression-context* :routine-default))
                           (let* ((expression (analyze-stored-expression default :default nil))
                                  (source (expr-type expression)))
                             ;; interpret_function_parameter_list uses COERCION_ASSIGNMENT.
                             (list :bound-default
                                   (if (and (not (in-unknown-constant-p expression))
                                            (not (eq source type))
                                            (sql-assignment-coercion-p source type))
                                       (list :cast expression :type type :typmod -1
                                             :routine-assignment-p t)
                                       (coerce-common-expression expression type))))))
                        (has-defaults-p
                         (ereport "42P13" "input parameters after one with a default value must also have defaults"))))))

(defun check-routine-input-replacement (names defaults parameters)
  "Preserve existing named-call and omitted-argument forms across replacement."
  (loop for old in names for (new) in parameters
        when (and old (not (equal old new)))
          do (ereport "42P13" "cannot change name of input parameter \"~a\"" old))
  (when (loop for old in defaults for parameter in parameters
                thereis (and old (null (third parameter))))
    (ereport "42P13" "cannot remove parameter defaults from existing function")))

(defun check-scalar-routine-replacement (prior ast parameters result-type row-oid)
  (unless (getf ast :replace)
    (ereport "42723" "function \"~a\" already exists with same argument types" (pg-routine-name prior)))
  (check-routine-owner prior)
  (unless (eq (pg-routine-procedure-p prior) (getf ast :procedure-p))
    (ereport "42809" "cannot change routine kind"))
  (unless (and (eq (pg-routine-result-type prior) result-type)
               (eql (pg-routine-result-row-type-oid prior) row-oid)
               (eq (pg-routine-returns-set-p prior) (getf ast :returns-set-p))
               (or (not (eq :record (pg-routine-result-type prior)))
                   (equal (pg-routine-result-fields prior) (getf ast :result-fields))))
    (ereport "42P13" "cannot change return type of existing function"))
  (check-routine-input-replacement (pg-routine-argument-names prior)
                                   (pg-routine-argument-defaults prior) parameters))

(defun routine-planner-estimate (option raw returns-set-p)
  "Read a positive catalog float from a COST or ROWS literal."
  (when raw
    (let* ((expression (analyze-expr raw nil))
           (literal (eval-expr expression nil))
           (number (if (sql-decimal-p literal) (sql-numeric-rational literal) literal))
           (value (sb-int:with-float-traps-masked (:overflow :underflow :inexact :invalid)
                    (float (float number 1.0d0) 1.0f0))))
      (unless (plusp value)
        (ereport "22023" "~a must be positive" option))
      (when (and (eq option :rows) (not returns-set-p))
        (ereport "22023" "ROWS is not applicable when function does not return a set"))
      value)))

(defun validated-routine-options (options)
  "Reject redundant options during DDL execution, after the raw statement has parsed."
  (loop for option in options for tail on options
        when (assoc (car option) (cdr tail))
          do (ereport "42601" "conflicting or redundant options"))
  options)

(defun routine-parallel-mode (name)
  (cond ((null name) :unsafe)
        ((string= name "safe") :safe)
        ((string= name "restricted") :restricted)
        ((string= name "unsafe") :unsafe)
        (t (ereport "42601" "parameter \"parallel\" must be SAFE, RESTRICTED, or UNSAFE"))))

(defun check-routine-leakproof-option (value)
  "Only a superuser may declare a routine leakproof."
  (when (and value (not (nth-value 1 (sql-current-role-identity))))
    (ereport "42501" "only superuser can define a leakproof function"))
  value)

(defun check-procedure-options (options)
  (when (some (lambda (option) (member (car option) '(:volatility :strict :leakproof :cost :rows :parallel)))
              options)
    (ereport "42P13" "invalid attribute in procedure definition")))

(defun check-routine-variadic-declaration (parameters modes procedure-p language)
  "Validate a variadic declaration before routine signature lookup."
  (let ((position (position :variadic modes)))
    (when position
      (let ((type (second (nth position parameters)))
            (following (nthcdr (1+ position) modes)))
        (unless (or (member type '(:any :variadic-any :anyarray :anycompatiblearray))
                    (sql-array-element-type type))
          (ereport "42P13" "VARIADIC parameter must be an array"))
        (when (find-if (lambda (mode) (not (eq mode :out))) following)
          (ereport "42P13" "VARIADIC parameter must be the last input parameter"))
        (when (and procedure-p following)
          (ereport "42P13" "VARIADIC parameter must be the last parameter"))
        (when (member type '(:any :variadic-any))
          (ecase language
            (:sql (ereport "42P13" "SQL functions cannot have arguments of type \"any\""))
            (:plpgsql (ereport "0A000" "PL/pgSQL functions cannot accept type \"any\""))))))))

(defun procedure-input-parameters (parameters modes &optional procedure-p)
  "Validate complete routine declarations and return the input parameters in order."
  (let ((names (make-hash-table :test #'equal))
        (default-seen-p nil))
    (loop for parameter in parameters for mode in modes
          for (name nil default) = parameter
          do (when name
               ;; SQL has separate input and output names. INOUT occupies both.
               (let ((directions (ecase mode ((:in :variadic) 1) (:out 2) (:inout 3)))
                     (prior (gethash name names 0)))
                 (unless (zerop (logand directions prior))
                   (ereport "42P13" "parameter name ~s used more than once" name))
                 (setf (gethash name names) (logior directions prior))))
             (when (eq mode :out)
               (when default (ereport "42P13" "only input parameters can have default values"))
               (when (and procedure-p default-seen-p)
                 (ereport "42P13" "procedure OUT parameters cannot appear after one with a default value")))
             (when default (setf default-seen-p t))
          unless (eq mode :out) collect parameter)))

(defun check-native-routine-replacement (routine oid ast parameters)
  "Validate immutable properties of an existing bootstrap signature before replacement."
  (let* ((name (scalar-builtin-name routine))
         (metadata (nth-value 1 (sql-native-procedure-by-oid oid)))
         (kind (or (nth 11 metadata) #\f))
         (procedure-p (getf ast :procedure-p))
         (result (if (scalar-builtin-record-fields routine)
                     :record
                     (scalar-builtin-result-type routine))))
    (unless (getf ast :replace)
      (ereport "42723" "function ~s already exists with same argument types" name))
    (unless (char= kind (if procedure-p #\p #\f))
      (ereport "42809" "cannot change routine kind"
               :detail (format nil "~s is a~a." name
                               (ecase kind
                                 (#\f " function")
                                 (#\p " procedure")
                                 (#\a "n aggregate function")
                                 (#\w " window function")))))
    (unless (and (eq result (getf ast :result-type))
                 (eq (not (null (ninth metadata))) (getf ast :returns-set-p)))
      (ereport "42P13" (if procedure-p
                           "cannot change whether a procedure has output parameters"
                           "cannot change return type of existing function")
               :hint (format nil "Use DROP ~a ~a first."
                             (if procedure-p "PROCEDURE" "FUNCTION")
                             (sql-regproc-output oid t))))
    (when (and (eq result :record)
               (not (equal (native-builtin-output-fields routine) (getf ast :result-fields))))
      (ereport "42P13" "cannot change return type of existing function"
               :detail "Row type defined by OUT parameters is different."
               :hint (format nil "Use DROP FUNCTION ~a first." (sql-regproc-output oid t))))
    (check-routine-input-replacement (sixth metadata) (tenth metadata) parameters)))

(defun prepare-scalar-sql-routine-ddl (transaction ast &optional (check-body-p t))
  "Build a detached routine descriptor and parse its body when requested."
  (let* ((result (getf ast :result-type))
         (row-oid (when (named-row-syntax-p result) (resolve-named-row-type result)))
         (result-type (if row-oid :record result))
         (reference (getf ast :name))
         (schema (routine-ddl-schema reference))
         (name (sql-relation-base-name reference))
         (modes (getf ast :parameter-modes))
         (parameters (if modes (procedure-input-parameters (getf ast :parameters) modes (getf ast :procedure-p))
                         (getf ast :parameters)))
         (types (mapcar #'second parameters))
         (signature (list schema name types))
         (prior (catalog-transaction-lookup transaction :routine signature))
         (options (validated-routine-options (getf ast :options)))
         (parallel (routine-parallel-mode (cdr (assoc :parallel options))))
         (leakproof-p (cdr (assoc :leakproof options)))
         (source (cdr (assoc :source options)))
         (body (getf ast :sql-body))
         (language-name (or (cdr (assoc :language options)) (when body "sql")))
         (language (cond ((equal language-name "sql") :sql)
                         ((equal language-name "plpgsql") :plpgsql)))
         (defaults nil)
         (native-oid nil))
    (when body
      (when source (ereport "42P13" "duplicate function body specified"))
      (unless (eq language :sql)
        (ereport "42P13" "inline SQL function body only valid for language SQL")))
    (unless language-name (ereport "42P13" "no language specified"))
    (unless language (ereport "0A000" "routine language \"~a\" is not supported" language-name))
    (when (getf ast :procedure-p)
      (check-procedure-options options))
    (check-routine-variadic-declaration (getf ast :parameters) modes (getf ast :procedure-p) language)
    (check-language-usage language)
    (check-routine-leakproof-option leakproof-p)
    (unless (or source body) (ereport "42P13" "no function body specified"))
    (setf defaults (prepare-routine-argument-defaults parameters))
    (let* ((fields (getf ast :result-fields))
           (duplicate (loop for (field) in fields
                            for tail on (cdr fields)
                            when (member field tail :key #'first :test #'equal)
                              return field)))
      (when duplicate
        (ereport "42P13" "parameter name \"~a\" used more than once" duplicate)))
    (when (> (length types) +max-routine-input-arguments+)
      (ereport "54023" "functions cannot have more than ~d arguments"
               +max-routine-input-arguments+))
    (multiple-value-bind (native oid)
        (sql-routine-by-signature name (list schema) types transaction)
      (when (scalar-builtin-p native)
        (check-native-routine-replacement native oid ast parameters)
        (when (or (and (getf ast :returns-set-p) (not (scalar-builtin-iterator native)))
                  (member :variadic-any (scalar-builtin-canonical-signature native)))
          (ereport "0A000" "replacing this native signature is not supported"))
        (setf native-oid oid)))
    (when prior (check-scalar-routine-replacement prior ast parameters result-type row-oid))
    (when (and (member :variadic modes)
               (member (car (last types)) '(:anyarray :anycompatiblearray)))
      (ereport "0A000" "this VARIADIC declaration is not supported"))
    (let ((statements (when (and check-body-p (not body))
                        (ecase language
                          (:sql (parse-scalar-sql-routine-statements source (getf ast :procedure-p)))
                          (:plpgsql (compile-do-source source))))))
      (let ((routine (make-pg-routine :oid (or (and prior (pg-routine-oid prior)) native-oid (allocate-oid))
                                      :schema schema :name name :argument-types types
                                      :argument-names (mapcar #'first parameters)
                                      :argument-defaults defaults
                                      :result-type result-type
                                      :result-row-type-oid row-oid
                                      :procedure-p (getf ast :procedure-p)
                                      :parameter-modes modes
                                      :result-fields (getf ast :result-fields)
                                      :returns-set-p (getf ast :returns-set-p)
                                      :cost (routine-planner-estimate :cost (cdr (assoc :cost options))
                                                                      (getf ast :returns-set-p))
                                      :rows (routine-planner-estimate :rows (cdr (assoc :rows options))
                                                                      (getf ast :returns-set-p))
                                      :language language :source (or source "")
                                      :owner (cond (prior (pg-routine-owner prior))
                                                   (native-oid (pg-role-name
                                                                (find +bootstrap-role-oid+ (sql-visible-roles)
                                                                      :key #'pg-role-oid)))
                                                   (t (current-user-name)))
                                      :description (and prior (pg-routine-description prior))
                                      :generation (if prior (1+ (pg-routine-generation prior)) 0)
                                      :volatility (or (cdr (assoc :volatility options)) :volatile)
                                      :parallel parallel
                                      :leakproof-p leakproof-p
                                      :strict-p (cdr (assoc :strict options)))))
        (when (and (pg-routine-declared-outputs-p routine)
                   check-body-p (eq :sql language) (null body) (null statements))
          (validate-sql-routine-result routine nil))
        (values routine statements prior body)))))

(defun routine-ddl-kind (routine-p procedure-p)
  (cond (routine-p "routine") (procedure-p "procedure") (t "function")))

(defun routine-ddl-kind-matches-p (routine routine-p procedure-p)
  (or routine-p (eq procedure-p (and (pg-routine-p routine) (pg-routine-procedure-p routine)))))

(defun check-routine-ddl-kind (routine reference routine-p procedure-p)
  (unless (routine-ddl-kind-matches-p routine routine-p procedure-p)
    (ereport "42809" "~@[~a.~]~a(~{~a~^, ~}) is not a ~a"
             (when (sql-relation-name-p reference) (sql-relation-name-schema reference))
             (sql-relation-base-name reference)
             (mapcar (lambda (type) (sql-format-type-name type -1))
                     (if (pg-routine-p routine) (pg-routine-argument-types routine)
                         (scalar-builtin-argument-types routine)))
             (routine-ddl-kind routine-p procedure-p))))

(defun full-routine-signature-candidates (name schemas arity transaction qualified-p)
  "Collect declaration signatures in PostgreSQL's routine catalog scan order.
The index orders by input-only types. With OUT arguments included, equal
declaration signatures can therefore be separated by another candidate."
  (let ((candidates nil))
    (map-routine-signature-candidates
     (lambda (routine oid argument-oids schema)
       (when (= (length argument-oids) arity)
         (let ((input-types
                 (if (pg-routine-p routine)
                     (pg-routine-argument-types routine)
                     (second (nth-value 1 (sql-native-procedure-by-oid oid))))))
           (push (list routine oid argument-oids
                       (position schema schemas :test #'equal)
                       (map 'vector #'sql-native-signature-type-oid input-types)
                       (sql-namespace-oid schema))
                 candidates))))
     name schemas transaction t)
    (if qualified-p
        candidates
        (sort candidates
              (lambda (left right)
                (let* ((a (fifth left))
                       (b (fifth right))
                       (length-order (- (length a) (length b)))
                       (order (if (zerop length-order) (compare-integer-vectors a b) length-order)))
                  (if (zerop order) (< (sixth left) (sixth right)) (minusp order))))))))

(defun merge-full-routine-signature-candidates (candidates)
  "Apply FuncnameGetCandidates' adjacent duplicate rule for unqualified lookup.
Keep the earlier path entry, or mark an equal-path duplicate ambiguous."
  (let ((accepted nil))
    (dolist (candidate candidates accepted)
      (let ((prior (first accepted)))
        (if (and prior (equal (third prior) (third candidate)))
            (cond ((< (fourth candidate) (fourth prior))
                   (setf (first accepted) candidate))
                  ((= (fourth candidate) (fourth prior))
                   (setf (second prior) nil)))
            (push candidate accepted))))))

(defun matching-full-routine-signature (name schemas types transaction procedure-p qualified-p report-ambiguity)
  "Resolve declaration types, matching PostgreSQL's kind and ambiguity checks."
  (let* ((target-oids (mapcar #'sql-native-signature-type-oid types))
         (candidates (full-routine-signature-candidates name schemas (length types) transaction qualified-p))
         (result nil)
         (result-oid nil))
    (unless qualified-p
      (setf candidates (merge-full-routine-signature-candidates candidates)))
    (dolist (candidate candidates)
      (destructuring-bind (routine oid argument-oids &rest key) candidate
        (declare (ignore key))
        (when (equal argument-oids target-oids)
          (unless oid (funcall report-ambiguity))
          (when (or (not procedure-p) (routine-ddl-kind-matches-p routine nil t))
            (when result (funcall report-ambiguity))
            (setf result routine result-oid oid)))))
    (values result result-oid)))

(defun find-routine-ddl-target (transaction reference specified-p types &key routine-p procedure-p all-arguments-p)
  "Resolve a routine DDL target by signature or require a unique visible overload."
  (let* ((name (sql-relation-base-name reference))
         (schema-name (when (sql-relation-name-p reference)
                        (sql-relation-name-schema reference)))
         (schemas (if schema-name (list schema-name) (effective-sql-search-path)))
         (result nil)
         (result-oid nil))
    (when specified-p
      (return-from find-routine-ddl-target
        (multiple-value-bind (input-match input-oid)
            (sql-routine-by-signature name schemas types transaction)
          (when all-arguments-p
            (flet ((ambiguous ()
                     (ereport "42725" "~a name \"~@[~a.~]~a\" is not unique"
                              (routine-ddl-kind routine-p procedure-p) schema-name name)))
              (multiple-value-bind (full-match full-oid)
                  (matching-full-routine-signature name schemas types transaction procedure-p schema-name #'ambiguous)
                (when full-match
                  (when (and input-match (not (eql input-oid full-oid))) (ambiguous))
                  (return-from find-routine-ddl-target (values full-match full-oid))))))
          (values input-match input-oid))))
    (map-routine-signature-candidates
     (lambda (routine oid signature-oids schema)
       (declare (ignore signature-oids schema))
       (when (routine-ddl-kind-matches-p routine routine-p procedure-p)
         (when result
           (let ((kind (routine-ddl-kind routine-p procedure-p)))
             (ereport "42725" "~a name \"~@[~a.~]~a\" is not unique" kind schema-name name
                      :hint (format nil "Specify the argument list to select the ~a unambiguously."
                                    kind))))
         (setf result routine result-oid oid)))
     name schemas transaction)
    (values result result-oid)))

(defun missing-routine-ddl-target (reference specified-p types &optional procedure-p)
  "Report the lookup error used for SQL routine catalog commands."
  (let ((name (sql-relation-base-name reference))
        (schema (when (sql-relation-name-p reference)
                  (sql-relation-name-schema reference))))
    (if specified-p
        (ereport "42883" "~:[function~;procedure~] ~@[~a.~]~a(~{~a~^, ~}) does not exist" procedure-p
                 (when schema (catalog-display-identifier schema))
                 (catalog-display-identifier name)
                 (mapcar (lambda (type) (sql-format-type-name type -1)) types))
        (ereport "42883" "could not find a ~:[function~;procedure~] named \"~@[~a.~]~a\"" procedure-p schema name))))

(defun check-routine-drop-permission (routine oid reference routine-p procedure-p)
  "Check routine kind and ownership before considering drop dependencies."
  (let* ((name (sql-relation-base-name reference))
         (schema (when (sql-relation-name-p reference)
                   (sql-relation-name-schema reference)))
         (native-p (scalar-builtin-p routine)))
    (when (and native-p (not routine-p) (not procedure-p)
               (eql (nth 11 (nth-value 1 (sql-native-procedure-by-oid oid))) #\a))
      (ereport "42809" "\"~@[~a.~]~a\" is an aggregate function" schema name
               :hint "Use DROP AGGREGATE to drop aggregate functions."))
    (check-routine-ddl-kind routine reference routine-p procedure-p)
    (multiple-value-bind (role-oid superuser-p) (sql-current-role-identity)
      ;; The bootstrap role owns the built-in schemas and the database.
      (unless (or superuser-p (eql role-oid +bootstrap-role-oid+)
                  (and (not native-p)
                       (string= (current-user-name) (pg-routine-owner routine))))
        (ereport "42501" "must be owner of ~a ~@[~a.~]~a"
                 (routine-ddl-kind routine-p procedure-p) schema name)))))

(defun missing-drop-object-message (issue)
  "Render the catalog object named by a DROP lookup failure."
  (format nil "~(~a~) \"~a\" does not exist"
          (drop-argument-type-issue-kind issue)
          (drop-argument-type-issue-name issue)))

(defun collect-sql-routines-to-drop (transaction ast on-missing)
  "Resolve and check ownership of each DROP FUNCTION or DROP ROUTINE target."
  (declare (dynamic-extent on-missing))
  (let ((routine-p (getf ast :routine-p))
        (procedure-p (getf ast :procedure-p))
        (notice-signatures (getf ast :notice-signatures))
        routines pinned)
    (dolist (signature (getf ast :signatures))
      (destructuring-bind (reference specified-p types &optional all-arguments-p) signature
        (let* ((notice-signature (pop notice-signatures))
               (schema (when (sql-relation-name-p reference)
                         (sql-relation-name-schema reference)))
               (missing-schema (and schema
                                    (not (find schema (sql-namespace-rows)
                                               :key (lambda (row) (aref row 1))
                                               :test #'string=))
                                    schema))
               (unresolved-type (find-if #'drop-argument-type-issue-p types))
               (missing-object (if missing-schema
                                   (make-drop-argument-type-issue :kind :schema :name missing-schema)
                                   unresolved-type)))
          (when (and unresolved-type (eq (drop-argument-type-issue-kind unresolved-type) :error))
            (ereport (drop-argument-type-issue-sqlstate unresolved-type)
                     "~a" (drop-argument-type-issue-message unresolved-type)))
          (multiple-value-bind (routine oid)
              (unless missing-object
                (find-routine-ddl-target transaction reference specified-p types
                                         :routine-p routine-p :procedure-p procedure-p
                                         :all-arguments-p all-arguments-p))
            (cond (routine
                   (check-routine-drop-permission routine oid reference routine-p procedure-p)
                   (if (or (scalar-builtin-p routine) (sql-native-procedure-by-oid oid))
                       (unless pinned (setf pinned oid))
                       (pushnew routine routines)))
                  ((getf ast :if-exists)
                   (funcall on-missing (car notice-signature) (cdr notice-signature) missing-object))
                  ((or unresolved-type missing-object)
                   ;; Without IF EXISTS, input types are resolved before the target schema.
                   (let ((issue (or unresolved-type missing-object)))
                     (ereport (if (eq (drop-argument-type-issue-kind issue) :schema)
                                  "3F000" "42704")
                              "~a" (missing-drop-object-message issue))))
                  (t (missing-routine-ddl-target reference specified-p types procedure-p)))))))
    (when pinned
      ;; C checks dependencies only after resolving all targets and checking ownership.
      (ereport "2BP01" "cannot drop function ~a because it is required by the database system"
               (sql-regproc-output pinned t)))
    routines))

(defun admit-staged-routine-ddl (transaction)
  (admit-staged-catalog-change transaction)
  (when (or *applying-transaction-ddl* (catalog-transaction-capture-ddl-p transaction))
    (ereport "0A000" "routine DDL is unsupported during logical capture")))

(defun validate-sql-routine-result (routine targets &optional result-query-p)
  (cond
    ((or (pg-routine-declared-outputs-p routine) (pg-routine-result-row-type-oid routine))
     (unless result-query-p (missing-sql-record-result))
     (unless (packed-routine-result-p routine targets)
       (routine-set-source-types targets routine (routine-result-fields routine))))
    ((not (pg-routine-procedure-p routine))
     (if (or (pg-routine-returns-set-p routine) (eq (pg-routine-result-type routine) :record))
         (routine-set-source-types targets routine)
         (scalar-routine-source-type targets (pg-routine-result-type routine))))))

(defun bind-sql-routine-body (routine body)
  "Bind SQL statements to catalog identities in the routine's argument scope."
  (flet ((return-query (expr)
           (list :type :select :targets (list (list :expr expr)))))
    (let* ((*sql-routine-parse-context* routine)
           (*query-parameter-types* (coerce (pg-routine-argument-types routine) 'vector))
           (statements (ecase (first body)
                         (:return (list (list :type :return :expr (second body))))
                         (:atomic (second body))))
           (relations nil) (attributes nil) (routines nil) (sequences nil)
           (syntax
             (loop for (statement . rest) on statements
                   for kind = (getf statement :type)
                   for query = (case kind
                                 (:return (return-query (getf statement :expr)))
                                 ((:select :insert :update :delete :merge) statement)
                                 (:call (ereport "0A000" "CALL is not yet supported in unquoted SQL function body"))
                                 (t (ereport "0A000" "cannot bind statement ~a in SQL routine body" kind)))
                   collect
                   (multiple-value-bind (prepared bound relation-oids attribute-ids sequence-ids routine-oids)
                       (if (eq (getf query :type) :select)
                           (with-write-catalog-locks
                             (analyze-view-query query :context :sql-routine-body))
                           (analyze-bound-routine-dml query))
                     (unless rest
                       (let* ((select-p (eq (getf query :type) :select))
                              (targets (getf prepared (if select-p :targets :returning))))
                         (validate-sql-routine-result routine targets (or select-p targets))))
                     (setf relations (union relation-oids relations :test #'eql)
                           attributes (union attribute-ids attributes :test #'equal)
                           sequences (union (mapcar #'cdr sequence-ids) sequences :test #'eql)
                           routines (union routine-oids routines :test #'eql))
                     (if (eq kind :return)
                         (list :type :return :query bound)
                         bound)))))
      (unless statements (validate-sql-routine-result routine nil))
      (make-pg-sql-routine-body
       :syntax (list (first body) syntax)
       :relation-dependencies (sort relations #'<)
       :attribute-dependencies attributes
       :sequence-dependencies (sort sequences #'<)
       :routine-dependencies (sort routines #'<)))))

(defun validate-scalar-sql-routine-body (routine statements)
  "Analyze the body without running it, including a recursive reference."
  (let ((*validating-sql-routine* routine)
        (*sql-routine-parse-context* routine)
        (*query-parameter-types* (coerce (pg-routine-argument-types routine) 'vector)))
    (loop for (statement . rest) on statements
          for select-p = (eq (getf statement :type) :select)
          for analyzed = (cond (select-p (prepare-select statement))
                               ((eq (getf statement :type) :call)
                                (when (getf (cdddr (prepare-call-statement statement)) :fields)
                                  (ereport "0A000" "calling procedures with output arguments is not supported in SQL functions"))
                                nil)
                               (t (analyze-dml-subqueries statement)))
          unless rest
            do (let ((targets (getf analyzed (if select-p :targets :returning))))
                 (validate-sql-routine-result routine targets (or select-p targets)))))
  routine)

(defun stage-validated-sql-routine (transaction routine prior sequences)
  "Stage a validated descriptor only against the routine it was prepared to replace."
  (with-write-catalog-locks
    (let ((signature (pg-routine-signature routine)))
      ;; Body validation runs outside the writer locks. Use the same
      ;; descriptor for replacement validation and the staging baseline.
      (unless (eq prior (catalog-transaction-lookup transaction :routine signature))
        (ereport "40001" "concurrent change to function ~a" (pg-routine-name routine)))
      (when (and (null prior) (sql-native-procedure-by-oid (pg-routine-oid routine))
                 (destructuring-bind (schema name types) signature
                   (not (eql (pg-routine-oid routine)
                             (nth-value 1 (sql-routine-by-signature name (list schema) types transaction))))))
        (ereport "40001" "concurrent change to function ~a" (pg-routine-name routine)))
      (catalog-transaction-stage transaction :routine signature routine
                                 :routine-sequence-dependencies sequences))))

(defun exec-stage-create-function (stream ast)
  (let ((transaction (begin-catalog-ddl)))
    (multiple-value-bind (routine statements sequences prior body)
        (with-write-catalog-locks
          (admit-staged-routine-ddl transaction)
          (multiple-value-bind (routine statements prior body)
              (prepare-scalar-sql-routine-ddl
               transaction ast (not (equal "off" (session-extra-setting-value "check_function_bodies"))))
            (values routine statements
                    (catalog-routine-sequence-dependencies
                     (catalog-transaction-database transaction) routine)
                    prior body)))
      (when body
        (setf (pg-routine-sql-body routine) (bind-sql-routine-body routine body)))
      (when statements
        (ecase (pg-routine-language routine)
          (:sql (validate-scalar-sql-routine-body routine statements))
          (:plpgsql (validate-plpgsql-block statements routine))))
      (stage-validated-sql-routine transaction routine prior sequences)))
  (send-command-complete stream (if (getf ast :procedure-p) "CREATE PROCEDURE" "CREATE FUNCTION")))

(defun require-routine-ddl-target (transaction ast)
  "Resolve a required routine and return its catalog OID."
  (destructuring-bind (reference specified-p types &optional all-arguments-p) (getf ast :signature)
    (let ((routine-p (getf ast :routine-p))
          (procedure-p (getf ast :procedure-p)))
      (multiple-value-bind (routine oid)
          (find-routine-ddl-target transaction reference specified-p types
                                   :routine-p routine-p :procedure-p procedure-p
                                   :all-arguments-p all-arguments-p)
        (unless routine (missing-routine-ddl-target reference specified-p types procedure-p))
        (check-routine-ddl-kind routine reference routine-p procedure-p)
        (values routine oid)))))

(defun stage-native-routine-identity (transaction oid namespace name canonical-name)
  "Persist a native identity change using the compact legacy move form when possible."
  (catalog-transaction-stage
   transaction :native-routine-namespace oid
   (if (string= name canonical-name)
       (unless (= namespace 11) namespace)
       (cons namespace name))))

(defun check-routine-signature-available (transaction schema name types)
  "Reject a move or rename to a visible catalog signature."
  (when (sql-routine-by-signature name (list schema) types transaction)
    (ereport "42723" "function ~a(~{~a~^, ~}) already exists in schema ~s"
             (catalog-display-identifier name)
             (mapcar (lambda (type) (sql-format-type-name type -1)) types)
             schema)))

(defun stage-routine-signature-change (transaction routine schema name)
  "Move or rename a routine while retaining its callable OID."
  (let* ((types (pg-routine-argument-types routine))
         (signature (list schema name types)))
    (check-routine-signature-available transaction schema name types)
    (let ((replacement (copy-pg-routine routine)))
      (setf (pg-routine-schema replacement) schema
            (pg-routine-name replacement) name)
      (incf (pg-routine-generation replacement))
      (catalog-transaction-stage transaction :routine (pg-routine-signature routine) nil)
      (catalog-transaction-stage transaction :routine signature replacement)
      (let* ((oid (pg-routine-oid replacement))
             (metadata (nth-value 1 (sql-native-procedure-by-oid oid))))
        (when metadata
          (stage-native-routine-identity transaction oid (sql-namespace-oid schema)
                                         name (first metadata)))))))

(defun resolve-routine-owner-specifier (specifier)
  "Resolve an OWNER TO role in the transaction's catalog view."
  (let ((name (sql-role-specifier-name specifier)))
    (unless (find name (sql-visible-roles) :key #'pg-role-name :test #'string=)
      (ereport "42704" "role ~s does not exist" name))
    name))

(defun stage-routine-owner (transaction routine owner)
  "Transfer ownership without changing the persistent routine identity."
  (unless (string= owner (pg-routine-owner routine))
    (check-routine-owner routine)
    ;; Without role memberships, a nonsuperuser who owns the function
    ;; cannot assume a different role.
    (unless (nth-value 1 (sql-current-role-identity))
      (ereport "42501" "must be able to SET ROLE ~s" owner))
    (let ((replacement (copy-pg-routine routine)))
      (setf (pg-routine-owner replacement) owner)
      (incf (pg-routine-generation replacement))
      (catalog-transaction-stage transaction :routine
                                 (pg-routine-signature routine) replacement))))

(defun stage-routine-option-changes (transaction routine options)
  "Stage changed execution attributes and invalidate cached routine metadata."
  (let ((options (validated-routine-options options))
        (replacement (copy-pg-routine routine)))
    (when (pg-routine-procedure-p routine)
      (check-procedure-options options))
    (check-routine-leakproof-option (cdr (assoc :leakproof options)))
    (dolist (option options)
      (destructuring-bind (name . value) option
        (ecase name
          (:volatility (setf (pg-routine-volatility replacement) value))
          (:strict (setf (pg-routine-strict-p replacement) value))
          (:leakproof (setf (pg-routine-leakproof-p replacement) value))
          (:parallel (setf (pg-routine-parallel replacement) (routine-parallel-mode value)))
          (:cost (setf (pg-routine-cost replacement)
                       (routine-planner-estimate name value (pg-routine-returns-set-p routine))))
          (:rows (setf (pg-routine-rows replacement)
                       (routine-planner-estimate name value (pg-routine-returns-set-p routine)))))))
    (unless (and (eq (pg-routine-volatility replacement) (pg-routine-volatility routine))
                 (eq (pg-routine-strict-p replacement) (pg-routine-strict-p routine))
                 (eq (pg-routine-leakproof-p replacement) (pg-routine-leakproof-p routine))
                 (eq (pg-routine-parallel replacement) (pg-routine-parallel routine))
                 (eql (pg-routine-cost replacement) (pg-routine-cost routine))
                 (eql (pg-routine-rows replacement) (pg-routine-rows routine)))
      (incf (pg-routine-generation replacement))
      (catalog-transaction-stage transaction :routine
                                 (pg-routine-signature routine) replacement))))

(defun stage-routine-schema-change (transaction routine schema)
  (unless (sql-namespace-oid schema)
    (ereport "3F000" "schema ~s does not exist" schema))
  (check-routine-catalog-schema-write schema)
  (let ((old-schema (pg-routine-schema routine)))
    (unless (string= schema old-schema)
      (when (or (string= schema "pg_toast") (string= old-schema "pg_toast"))
        (ereport "0A000" "cannot move objects into or out of TOAST schema"))
      (stage-routine-signature-change transaction routine schema (pg-routine-name routine)))))

(defun stage-native-routine-identity-change (transaction oid &key schema name)
  "Stage a native routine move or rename without changing its implementation."
  (let ((metadata (nth-value 1 (sql-native-procedure-by-oid oid))))
    (unless metadata
      (ereport "XX000" "cache lookup failed for function ~d" oid))
    (destructuring-bind (canonical-name types &rest properties) metadata
      (declare (ignore properties))
      (multiple-value-bind (visible-name previous-namespace)
          (sql-native-routine-visible-identity
           oid canonical-name (catalog-transaction-database transaction) transaction)
        (let ((namespace (if schema (sql-namespace-oid schema) previous-namespace)))
          (unless namespace (ereport "3F000" "schema ~s does not exist" schema))
          (multiple-value-bind (role-oid superuser-p) (sql-current-role-identity)
            (unless (or superuser-p (eql role-oid +bootstrap-role-oid+))
              (ereport "42501" "must be owner of function ~a" visible-name)))
          (when (or name (/= namespace previous-namespace))
            (when (and (/= namespace previous-namespace)
                       (or (= namespace 99) (= previous-namespace 99)))
              (ereport "0A000" "cannot move objects into or out of TOAST schema"))
            (let ((target-name (or name visible-name))
                  (target-schema (or schema (sql-regnamespace-output namespace))))
              (check-routine-signature-available transaction target-schema target-name types)
              (stage-native-routine-identity transaction oid namespace target-name canonical-name))))))))

(defun exec-stage-alter-function (stream ast)
  "Stage a routine identity, ownership, or execution-attribute change."
  (let ((transaction (begin-catalog-ddl)))
    (with-write-catalog-locks
      (admit-staged-routine-ddl transaction)
      (let* ((owner-specifier (getf ast :new-owner))
             (owner (when owner-specifier (resolve-routine-owner-specifier owner-specifier)))
             (new-name (getf ast :new-name))
             (new-schema (getf ast :new-schema)))
        (multiple-value-bind (routine oid) (require-routine-ddl-target transaction ast)
          (when (getf ast :aggregate-p)
            (unless (and (scalar-builtin-p routine)
                         (eql #\a (nth 11 (nth-value 1 (sql-native-procedure-by-oid oid)))))
              (ereport "42809" "routine is not an aggregate")))
          (cond ((scalar-builtin-p routine)
                 (cond (new-schema
                        (stage-native-routine-identity-change transaction oid :schema new-schema))
                       (new-name
                        (stage-native-routine-identity-change transaction oid :name new-name))
                       (t (ereport "0A000" "altering native functions is not supported"))))
                (t
                 (unless owner (check-routine-owner routine))
                 (cond (owner (stage-routine-owner transaction routine owner))
                       (new-name
                        (stage-routine-signature-change transaction routine
                                                        (pg-routine-schema routine) new-name))
                       (new-schema (stage-routine-schema-change transaction routine new-schema))
                       (t (stage-routine-option-changes transaction routine (getf ast :options))))))))))
  (send-command-complete stream (cond ((getf ast :aggregate-p) "ALTER AGGREGATE")
                                      ((getf ast :routine-p) "ALTER ROUTINE")
                                      ((getf ast :procedure-p) "ALTER PROCEDURE")
                                      (t "ALTER FUNCTION"))))

(defun exec-stage-comment-function (stream ast)
  "Stage routine metadata without changing the callable's signature or generation."
  (let ((transaction (begin-catalog-ddl)))
    (with-write-catalog-locks
      (admit-staged-routine-ddl transaction)
      (let ((routine (require-routine-ddl-target transaction ast))
            (description (getf ast :description)))
        (when (scalar-builtin-p routine)
          (ereport "0A000" "comments on native functions are not supported"))
        (check-routine-owner routine)
        (when (equal description "") (setf description nil))
        (unless (equal description (pg-routine-description routine))
          (let ((replacement (copy-pg-routine routine)))
            (setf (pg-routine-description replacement) description)
            (catalog-transaction-stage transaction :routine
                                       (pg-routine-signature routine) replacement))))))
  (send-command-complete stream "COMMENT"))

(defun send-missing-drop-routine-notice (stream ast notice-name notice-type-names missing-object)
  (send-notice stream
               (if missing-object
                   (format nil "~a, skipping" (missing-drop-object-message missing-object))
                   (format nil "~a ~a(~{~a~^,~}) does not exist, skipping"
                           (routine-ddl-kind (getf ast :routine-p) (getf ast :procedure-p))
                           notice-name notice-type-names))))

(defun exec-stage-drop-function (stream ast)
  (let* ((transaction (begin-catalog-ddl))
         (roots
           (with-write-catalog-locks
             (collect-sql-routines-to-drop
              transaction ast
              (lambda (notice-name notice-type-names missing-object)
                (send-missing-drop-routine-notice stream ast notice-name notice-type-names missing-object)))))
         (cascade-p (getf ast :cascade)))
    (when roots
      (multiple-value-bind (routines views dependencies indexes)
          (with-write-lock
            (if cascade-p
                (plan-stored-regclass-cascade transaction nil :routine-roots roots)
                (let ((dependents (routine-dependents transaction roots)))
                  (when dependents
                    (let ((dependent (first dependents)))
                      (ereport "2BP01"
                               (if (pg-routine-sql-body dependent)
                                   "function ~s depends on the function"
                                   "an argument default of function ~s depends on the function")
                               (pg-routine-name dependent))))
                  (values roots nil (table-expression-drop-dependencies transaction roots)))))
        (when (and dependencies (not cascade-p))
          (ereport "2BP01" "stored expressions on table ~s depend on the function"
                   (pg-class-name (caar dependencies))))
        (when (and cascade-p (or dependencies indexes))
          (acquire-transaction-relation-locks
           (append (mapcar (lambda (entry) (pg-class-relfilenode (first entry))) dependencies)
                   (with-write-lock (cascade-index-relation-locks indexes)))))
        (with-write-catalog-locks
          (ensure-current-cascade-routines routines)
          (unless cascade-p
            (let ((dependents (routine-dependent-indexes transaction routines)))
              (when dependents
                (ereport "2BP01" "index ~s depends on the function" (pg-index-name (first dependents))))))
          (if cascade-p
              (dolist (view views) (ensure-current-table view))
              (let ((dependents (routine-dependent-views transaction routines)))
                (when dependents
                  (ereport "2BP01" "view ~s depends on the function" (pg-class-name (first dependents))))))
          (admit-staged-routine-ddl transaction)
          (stage-cascade-dependent-drops transaction routines views dependencies indexes)))))
  (send-command-complete stream (cond ((getf ast :routine-p) "DROP ROUTINE")
                                      ((getf ast :procedure-p) "DROP PROCEDURE")
                                      (t "DROP FUNCTION"))))

(defun sequence-drop-query-roots (transaction sequences)
  "Resolve the direct view and routine roots for a staged sequence drop."
  (let ((database (catalog-transaction-database transaction))
        (names (mapcar #'pg-sequence-name sequences))
        (oids (mapcar #'pg-sequence-oid sequences))
        (routines nil)
        (views nil))
    (do-visible-catalog-relations (routine database :routine)
      (when (or (some (lambda (oid) (catalog-sql-routine-body-uses-sequence-p routine oid)) oids)
                (intersection names (catalog-routine-default-sequence-names routine) :test #'string=))
        (push routine routines)))
    (do-visible-catalog-relations (table database :table)
      (let ((definition (pg-class-view-definition table)))
        (when (and definition
                   (some (lambda (oid)
                           (rassoc oid (pg-view-definition-sequence-dependencies definition) :test #'eql))
                         oids))
          (push table views))))
    (values routines views)))

(defun exec-stage-drop-sequence (stream ast)
  "Stage a sequence and its cascade as one WAL-backed catalog transaction."
  (let ((transaction (begin-catalog-ddl))
        (sequences nil)
        (routines nil)
        (views nil)
        (expressions nil)
        (indexes nil))
    (with-write-lock
      (dolist (name (getf ast :names))
        (let ((sequence (lookup-sequence name)))
          (cond (sequence (pushnew sequence sequences))
                ((or (lookup-sql-relation name) (lookup-index name))
                 (ereport "42809" "~s is not a sequence" name))
                ((getf ast :if-exists)
                 (send-notice stream (format nil "sequence ~s does not exist, skipping" name)))
                (t (ereport "42P01" "sequence ~s does not exist" name)))))
      (when sequences
        (multiple-value-bind (routine-roots view-roots) (sequence-drop-query-roots transaction sequences)
          (multiple-value-setq (routines views expressions indexes)
            (plan-stored-regclass-cascade transaction nil :routine-roots routine-roots :view-roots view-roots
                                                          :sequence-names (mapcar #'pg-sequence-name sequences))))))
    (when sequences
      (acquire-transaction-relation-locks
       (append (mapcar (lambda (dependency) (pg-class-relfilenode (first dependency))) expressions)
               (with-write-lock (cascade-index-relation-locks indexes))))
      (with-write-catalog-locks
        (dolist (sequence sequences)
          (unless (eq sequence (lookup-sequence (pg-sequence-name sequence)))
            (ereport "40001" "sequence ~s changed during cascade planning" (pg-sequence-name sequence))))
        (ensure-current-cascade-routines routines)
        (dolist (view views) (ensure-current-table view))
        (admit-staged-catalog-change transaction)
        (when (or *applying-transaction-ddl* (catalog-transaction-capture-ddl-p transaction))
          (ereport "0A000" "DROP SEQUENCE CASCADE is unsupported during logical capture"))
        (stage-cascade-dependent-drops transaction routines views expressions indexes)
        (catalog-transaction-remove-publication-sequences transaction (mapcar #'pg-sequence-name sequences))
        (dolist (sequence sequences)
          (catalog-transaction-stage transaction :sequence (pg-sequence-name sequence) nil))))
    (send-command-complete stream "DROP SEQUENCE")))
