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

(defun parse-scalar-sql-routine-statements (source &optional procedure-p)
  "Check admitted SQL body statements and the final result required by functions."
  (let ((statements (parse-statements source)))
    (unless (or procedure-p statements)
      (ereport "42P13" "empty function body"))
    (dolist (statement statements)
      (unless (member (getf statement :type) '(:select :insert :update :delete :merge :call))
        (ereport "0A000" "statement type ~a is not supported in a SQL function"
                 (getf statement :type))))
    (unless procedure-p
      (let ((last (car (last statements))))
        (unless (or (eq (getf last :type) :select) (getf last :returning))
          (ereport "42P13" "function's final statement must be SELECT or have RETURNING"))))
    statements))

(defparameter *parsed-routine-bodies* (make-hash-table :test #'eq :weakness :key)
  "Raw routine syntax by visible descriptor. Reset on executor code reload.")

(defvar *parsed-routine-body-lock*
  (sb-thread:make-mutex :name "pg routine body cache"))

(defun copy-stored-routine-syntax (syntax)
  "Detach raw parse nodes, including relation structs the datum copier shares."
  (typecase syntax
    ((or symbol number character) syntax)
    (string (copy-seq syntax))
    (sql-derived-relation
     (make-sql-derived-relation :query (copy-stored-routine-syntax (sql-derived-relation-query syntax))))
    (sql-relation-name
     (make-sql-relation-name :schema (copy-stored-routine-syntax (sql-relation-name-schema syntax))
                             :name (copy-stored-routine-syntax (sql-relation-name-name syntax))))
    (cons
     (let* ((head (cons nil nil))
            (tail head))
       (loop for node = syntax then (cdr node)
             do (setf (car tail) (copy-stored-routine-syntax (car node)))
             while (consp (cdr node))
             do (setf (cdr tail) (cons nil nil)
                      tail (cdr tail))
             finally (setf (cdr tail) (copy-stored-routine-syntax (cdr node))))
       head))
    (simple-vector (map 'vector #'copy-stored-routine-syntax syntax))
    (t (copy-query-sort-value syntax))))

(defun cached-stored-routine-body (routine)
  "Return the shared, read-only syntax for the visible descriptor.
Keep observed parsing separate because it retains nested statement text."
  (let ((mode (if *statement-statistics-store* 1 0)))
    (sb-thread:with-mutex (*parsed-routine-body-lock*)
      (let* ((entries (gethash routine *parsed-routine-bodies*))
             (cached (and entries (svref entries mode))))
        (or cached
            (let ((parsed (ecase (pg-routine-language routine)
                            (:sql
                             (let ((body (pg-routine-sql-body routine)))
                               (if body
                                   (loop for statement in (second (pg-sql-routine-body-syntax body))
                                         collect (if (eq (getf statement :type) :return)
                                                     (getf statement :query)
                                                     statement))
                                   (parse-scalar-sql-routine-statements (pg-routine-source routine) (pg-routine-procedure-p routine)))))
                            (:plpgsql (validate-plpgsql-block
                                       (compile-do-source (pg-routine-source routine)) routine)))))
              (unless entries
                (setf entries (make-array 2 :initial-element nil)
                      (gethash routine *parsed-routine-bodies*) entries))
              (setf (svref entries mode) parsed)))))))

(defvar *select-plpgsql-body-cache* nil
  "Last validated PL/pgSQL body in the current SELECT slice, or NIL outside a slice.")

(defun select-plpgsql-routine-body (routine)
  "Reuse read-only syntax without locking on each call.
Descriptor and table identity invalidate a hit after replacement or reload.
Observed bodies retain nested statement text."
  (let ((entry *select-plpgsql-body-cache*)
        (table *parsed-routine-bodies*)
        (observed-p (not (null *statement-statistics-store*))))
    (if (and (consp entry) (eq routine (first entry))
             (eq table (second entry)) (eq observed-p (third entry)))
        (cdddr entry)
        (let ((body (cached-stored-routine-body routine)))
          (when entry
            (setf *select-plpgsql-body-cache* (list* routine table observed-p body)))
          body))))

(defun parsed-stored-routine-body (routine)
  "Return an owned copy of cached routine syntax for SQL execution and callers."
  (copy-stored-routine-syntax (cached-stored-routine-body routine)))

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

(defvar *sql-routine-call-depth* 0)

(declaim (inline check-sql-routine-call-depth))

(defun check-sql-routine-call-depth ()
  (when (>= *sql-routine-call-depth* 64)
    (ereport "54001" "SQL routine stack depth limit exceeded")))

(defun scalar-routine-source-type (targets result-type)
  "Validate a scalar SQL result descriptor and return its input type."
  (let ((source-type (getf (first targets) :type)))
    (unless (and targets (null (rest targets))
                 (sql-assignment-coercion-p source-type result-type))
      (ereport "42P13" "return type mismatch in function declared to return ~a"
               (sql-type-display-name result-type)))
    source-type))

(defun evaluate-scalar-routine-select (statement result-type)
  "Read the first result row and close the plan, including on an early return."
  (with-admitted-routine-select (plan targets relations) (plan-select-query statement)
    (let ((source-type (scalar-routine-source-type targets result-type)))
      (map-query-plan-rows
       plan relations
       (lambda (row)
         (return-from evaluate-scalar-routine-select
           (sql-cast-value (copy-subquery-value (aref (car row) 0))
                           source-type result-type -1)))))
    +null+))

(defun scalar-routine-dml-executor (statement)
  (case (getf statement :type)
    (:insert #'exec-insert)
    (:update #'exec-update)
    (:delete #'exec-delete)
    (:merge #'exec-merge)))

(defun call-with-sql-routine-statement (routine function)
  "Stable routines retain the caller snapshot; volatile statements get a fresh command ID."
  (declare (dynamic-extent function))
  (if (and *backend* (eq (pg-routine-volatility routine) :volatile))
      (call-with-fresh-routine-snapshot function)
      (let ((*fresh-routine-statement-p* nil)) (funcall function))))

(defun call-with-routine-dml-returning (executor statement &key receiver projector retained-rows live-receiver)
  "Deliver RETURNING rows through a sealed spool or a private procedural receiver.
The live receiver validates the descriptor and takes rows during execution.
A no-op sealed callback keeps statement ownership and suppresses wire output."
  (when (backend-transaction-read-only-p)
    (ereport "25006" "cannot execute ~a in a read-only transaction"
             (symbol-name (getf statement :type))))
  (let* ((*defer-command-complete-p* t)
         (*deferred-command-completes* nil)
         (*select-suppress-description* nil)
         (*wal-row-page-write-p* t)
         (*dml-returning-spool* (when (getf statement :returning) (make-query-row-spool)))
         (*dml-returning-receiver* (or receiver (when live-receiver (constantly nil))))
         (*dml-returning-live-receiver*
           (when live-receiver (cons *dml-returning-spool* live-receiver)))
         (*dml-returning-spool-limit*
           (when (and *dml-returning-spool* retained-rows)
             (cons *dml-returning-spool* retained-rows)))
         (*dml-returning-spool-projector*
           (when projector (cons *dml-returning-spool* projector))))
    (unwind-protect
         (progn
           (note-backend-command-id-used)
           (funcall executor nil statement))
      (when *dml-returning-spool* (close-query-row-spool *dml-returning-spool*)))))

(defun execute-scalar-routine-dml (executor statement result-type)
  "Coerce every returned row, retaining the first value as the scalar result."
  (let ((result +null+)
        (source-type nil))
    (call-with-routine-dml-returning
     executor statement
     :receiver
     (lambda (spool targets tag count)
       (declare (ignore spool tag count))
       (when (and result-type (not source-type))
         (scalar-routine-source-type targets result-type)))
     :projector
     (when result-type
       (lambda (row targets)
         (let* ((first-p (null source-type))
                (source (or source-type
                            (setf source-type (scalar-routine-source-type targets result-type))))
                (value (sql-cast-value (copy-subquery-value (aref row 0)) source result-type -1)))
           (when first-p (setf result value))
           (vector value)))))
    result))

(defun execute-sql-routine-statement (routine statement result-type)
  (call-with-sql-routine-statement
   routine
   (lambda ()
     (let ((executor (scalar-routine-dml-executor statement)))
       (cond
         ((eq (getf statement :type) :call) (invoke-call-statement statement routine))
         (executor
          (unless (eq (pg-routine-volatility routine) :volatile)
            (ereport "0A000" "~a is not allowed in a non-volatile function" (getf statement :type)))
          (execute-scalar-routine-dml executor statement result-type))
         (result-type (evaluate-scalar-routine-select statement result-type))
         (t (exec-perform statement)))))))

(defparameter *simple-sql-routine-evaluators* (make-hash-table :test #'eq :weakness :key)
  "Evaluators for dependency-free scalar expressions keyed by routine descriptor.")

(defun integer-routine-comparison-predicate (operator)
  (cdr (assoc operator '(("=" . =) ("<>" . /=) ("<" . <) ("<=" . <=)
                         (">" . >) (">=" . >=))
              :test #'string=)))

(defun simple-routine-expression-p (expression &optional analyzed-p column-mode)
  "Admit only scalar operations with no name or session-dependent semantics.
A non-NIL COLUMN-MODE admits row slots. :NATIVE-INTEGER-CALLS also
admits exact strict immutable integer calls on analyzed arguments."
  (and (or (not analyzed-p) (member (expr-type expression) '(:int2 :int4 :int8 :text :varchar :bool)))
       (case (first expression)
         ((:const :parameter) t)
         (:column (not analyzed-p))
         (:col column-mode)
         (:case-test (and analyzed-p (eq column-mode :native-integer-calls)))
         (:func
          (and analyzed-p (eq column-mode :native-integer-calls)
               (native-integer-evaluator expression)
               (every (lambda (child) (simple-routine-expression-p child t column-mode))
                      (third expression))))
         (:unary
          (and (member (second expression) '("+" "-") :test #'string=)
               (or (not analyzed-p) (member (expr-type expression) '(:int2 :int4 :int8)))
               (simple-routine-expression-p (third expression) analyzed-p column-mode)))
         (:cast
          (and (member (if analyzed-p (expr-type expression) (third expression))
                       '(:int2 :int4 :int8))
               (or (not analyzed-p)
                   (member (expr-type (second expression)) '(:int2 :int4 :int8)))
               (simple-routine-expression-p (second expression) analyzed-p column-mode)))
         (:binop
          (and (if analyzed-p
                   (let ((type (expr-type expression))
                         (operator (second expression)))
                     (or (and (member type '(:int2 :int4 :int8))
                              (member operator '("+" "-" "*" "/" "%") :test #'string=))
                         (and (eq type :bool)
                              (integer-routine-comparison-predicate operator)
                              (member (expr-type (third expression)) '(:int2 :int4 :int8))
                              (member (expr-type (fourth expression)) '(:int2 :int4 :int8)))))
                   (or (member (second expression) '("+" "-" "*" "/" "%" "||") :test #'string=)
                       (integer-routine-comparison-predicate (second expression))))
               (simple-routine-expression-p (third expression) analyzed-p column-mode)
               (simple-routine-expression-p (fourth expression) analyzed-p column-mode)))
         (:concat (and analyzed-p
                       (simple-routine-expression-p (second expression) t column-mode)
                       (simple-routine-expression-p (third expression) t column-mode))))))

(defun scalar-select-keeps-row-p (key count)
  "Recognize literal row counts that preserve a source-free SELECT's single row.
Leave dynamic counts, invalid ranges and suppressed rows to the iterator."
  (when (member key '(:limit :offset))
    (let ((value (if (and (consp count) (eq (first count) :const)) (second count) count)))
      (or (eq value +null+)
          (and (integerp value)
               (if (eq key :offset) (zerop value) (<= 1 value +int8-max+)))))))

(defmacro with-sql-routine-analysis ((routine input-collation) &body body)
  "Analyze a SQL body with its declared parameters, independent of
the caller's bound parameter values and procedural variables."
  `(let* ((*plpgsql-execution-p* nil)
          (*sql-routine-parse-context* ,routine)
          (*sql-routine-input-collation* ,input-collation)
          (*query-parameter-types* (coerce (pg-routine-argument-types *sql-routine-parse-context*) 'vector))
          (*query-parameter-values* nil))
     ,@body))

(defun prepare-simple-sql-routine-expression (routine &optional input-collation execution-p)
  "Retain the typed expression of one source-free SELECT.
Execution may ignore literal counts that keep the row. Portal inlining
still rejects LIMIT and OFFSET to preserve routine replacement behavior."
  (let* ((statements (parsed-stored-routine-body routine))
         (statement (first statements))
         (targets (getf statement :targets)))
    (when (and (null (rest statements)) (eq (getf statement :type) :select)
               (null (rest targets))
               (loop for (key value) on statement by #'cddr
                     always (or (null value) (member key '(:type :targets))
                                (and execution-p (scalar-select-keeps-row-p key value))))
               (simple-routine-expression-p (getf (first targets) :expr)))
      (with-sql-routine-analysis (routine input-collation)
        ;; Index validation already holds the writer lock. The admitted
        ;; SELECT has no sources or plan-dependent expression nodes.
        (let* ((query (if (sb-thread:holding-mutex-p *write-lock*)
                          (prepare-select-internal statement)
                          (query-plan-prepared (plan-select-query statement))))
               (prepared (getf query :targets))
               (expression (getf (first prepared) :expr)))
          (when (simple-routine-expression-p expression t)
            (scalar-routine-source-type prepared (pg-routine-result-type routine))
            (values expression (or (getf statement :offset) (getf statement :limit)))))))))

(defun cheap-repeated-routine-argument-p (argument)
  "Recognize cheap immutable inputs for portal descriptor retention.
C's scalar SQL inliner allows up to ten operator costs for repeated inputs.
The simple-expression subset excludes calls, subplans and contextual operations."
  (or (member (first argument) '(:col :const :parameter))
      (and (simple-routine-expression-p argument t t)
           (let ((operators 0))
             (not (some-local-plan-expression
                   (lambda (node walk)
                     (declare (ignore walk))
                     (and (member (first node) '(:binop :concat :cast :unary))
                          (> (incf operators) 10)))
                   argument))))))

(defun sql-inline-unused-arguments (routine arguments expression)
  "Return the mask of unused inputs, or NIL if substitution could duplicate
an expensive input or omit a required evaluation."
  (unless (and (every #'identity arguments)
               (not (some-local-plan-expression
                     (lambda (node walk)
                       (declare (ignore walk))
                       (eq (first node) :case-test))
                     arguments)))
    (return-from sql-inline-unused-arguments nil))
  (let ((uses (make-array (length arguments) :initial-element 0)))
    (some-local-plan-expression
     (lambda (node walk)
       (declare (ignore walk))
       (when (eq (first node) :parameter)
         (incf (aref uses (1- (second node)))))
       nil)
     expression)
    (loop with unused = 0
          for argument in arguments for count across uses for index from 0
          do (cond ((zerop count)
                    (when (pg-routine-strict-p routine)
                      (return-from sql-inline-unused-arguments nil))
                    ;; C folds arguments before inlining. Preserve constant
                    ;; errors without evaluating volatile or row-dependent work.
                    (having-gate-value (having-gate-skeleton argument))
                    (setf unused (logior unused (ash 1 index))))
                   ((and (> count 1) (not (cheap-repeated-routine-argument-p argument)))
                    (return-from sql-inline-unused-arguments nil)))
          finally (return unused))))

(defun routine-planning-fallback (condition &optional fallback)
  "An optional analysis can defer an ordinary SQL error to execution.
Never discard a cancellation or a fatal condition during such a probe."
  (when (or (fatal-error-p condition) (equal (pg-error-sqlstate condition) "57014"))
    (error condition))
  fallback)

(defun portal-inline-sql-routine-p (routine arguments &optional input-collation)
  "Recognize source-free SQL bodies whose definition can belong to a portal plan.
The existing simple-expression compiler admits only immutable, strict operators.
Retain the descriptor only when repeated inputs meet C PostgreSQL's scalar
inlining rules for cost and volatility."
  (when (and (eq (pg-routine-language routine) :sql)
             (not (pg-routine-returns-set-p routine)))
    (let ((expression (handler-case (prepare-simple-sql-routine-expression routine input-collation)
                        (pg-error (e) (routine-planning-fallback e)))))
      (when (and expression (eq (expr-type expression) (pg-routine-result-type routine)))
        (let ((unused (sql-inline-unused-arguments routine arguments expression)))
          (when unused
            (values t unused
                    (and (null (rest arguments))
                         (eq (first expression) :parameter)
                         (eql (second expression) 1)
                         (eq (pg-routine-volatility routine) :immutable))
                    expression)))))))

(defvar *planning-bootstrap-routines* nil
  "Bootstrap routine OIDs whose bodies are being considered for inlining.")

(defun bind-bootstrap-routine-execution (call routine)
  "Plan a replacement body while retaining the original compiled dispatch when it cannot inline."
  (let ((oid (pg-routine-oid routine)))
    (multiple-value-bind (native metadata) (sql-native-procedure-by-oid oid)
      (when native
        (let ((fixed-p (member (seventh metadata) '(nil :internal)))
              (arguments (third call)))
          (setf (getf (cdddr call) :bootstrap-routine-oid) oid)
          (when fixed-p
            (setf (getf (cdddr call) :bootstrap-fixed-p) t))
          (unless (or *select-analysis-only-p*
                      (pg-routine-returns-set-p routine)
                      (eq (pg-routine-result-type routine) :record)
                      (member oid *planning-bootstrap-routines*)
                      (member *persistent-expression-context* '(:routine-default :table-expression))
                      (and fixed-p (eq (pg-routine-volatility routine) :immutable)
                           (every #'immutable-literal-expression-p arguments)))
            (let ((*planning-bootstrap-routines* (cons oid *planning-bootstrap-routines*)))
              (multiple-value-bind (admitted-p unused identity-p expression)
                  (portal-inline-sql-routine-p routine arguments
                                               (getf (cdddr call) :routine-input-collation))
                (declare (ignore identity-p))
                (when admitted-p
                  (setf (getf (cdddr call) :portal-inline-routine) routine
                        (getf (cdddr call) :bootstrap-inline-evaluator)
                        (make-simple-routine-expression-evaluator expression))
                  (when (plusp unused)
                    (setf (getf (cdddr call) :portal-inline-unused-arguments) unused))))))))))
  call)

(defun make-simple-routine-expression-evaluator (expression &optional (argument-layout :list) concat-length-p)
  "Bind callbacks to the validated operators and input layout.
:ROW reads columns from the row and parameters from the current Bind.
For a text concatenation, CONCAT-LENGTH-P also returns a length callback
sharing the compiled operands."
  (labels ((compile-child (child)
             (make-simple-routine-expression-evaluator child argument-layout)))
    (ecase (first expression)
      (:const
       (let ((value (second expression)))
         (lambda (arguments) (declare (ignore arguments)) value)))
      (:col
       (let ((slot (1- (second expression))))
         (lambda (row) (aref row slot))))
      (:parameter
       (let* ((parameter (second expression))
              (slot (1- parameter)))
         (ecase argument-layout
           (:row
            (lambda (row)
              (declare (ignore row))
              (query-parameter-slot parameter *query-parameter-values*)))
           (:scalar
            (unless (zerop slot) (ereport "42P02" "there is no parameter $~a" parameter))
            #'identity)
           (:list
            (lambda (arguments)
              (let ((tail (nthcdr slot arguments)))
                (unless (consp tail) (ereport "42P02" "there is no parameter $~a" parameter))
                (car tail))))
           (:vector (lambda (arguments) (svref arguments slot))))))
      (:case-test (lambda (row) (declare (ignore row)) *simple-case-value*))
      (:func
       (let* ((evaluate (native-integer-evaluator expression))
              (arguments (third expression))
              (left (compile-child (first arguments))))
         (if (rest arguments)
             (let ((right (compile-child (second arguments))))
               (lambda (row)
                 ;; Strict calls still evaluate both arguments before testing NULL.
                 (let ((a (funcall left row)) (b (funcall right row)))
                   (if (or (eq a +null+) (eq b +null+)) +null+ (funcall evaluate a b)))))
             (lambda (row)
               (sql-strict-let ((value (funcall left row))) (funcall evaluate value))))))
      (:unary
       (let ((type (expr-type expression))
             (evaluate (compile-child (third expression))))
         (if (string= (second expression) "+")
             evaluate
             (lambda (arguments)
               (sql-strict-let ((value (funcall evaluate arguments)))
                 (sql-negate-value type value))))))
      (:cast
       (let* ((operand (second expression))
              (source (expr-type operand))
              (target (expr-type expression))
              (typmod (expr-typmod expression))
              (evaluate (compile-child operand)))
         (lambda (arguments)
           (sql-cast-value (funcall evaluate arguments) source target typmod))))
      (:binop
       (let ((operator (second expression))
             (type (expr-type expression))
             (left (third expression))
             (right (fourth expression)))
         ;; Bind direct column pairs like ExecInitExpr's variable steps.
         ;; Share the operator, SQL NULL and overflow rules with computed operands.
         (macrolet ((binary-reader ((a b) left right &body body)
                      `(if (and (eq argument-layout :row)
                                (eq (first ,left) :col) (eq (first ,right) :col))
                           (let ((i (1- (second ,left))) (j (1- (second ,right))))
                             (lambda (row)
                               (multiple-value-bind (,a ,b)
                                   (if (simple-vector-p row)
                                       (values (svref row i) (svref row j))
                                       (values (aref row i) (aref row j)))
                                 ,@body)))
                           (let ((read-left (compile-child ,left)) (read-right (compile-child ,right)))
                             (lambda (arguments)
                               (let ((,a (funcall read-left arguments)) (,b (funcall read-right arguments)))
                                 ,@body))))))
           (case type
             (:bool
              (let ((predicate (integer-routine-comparison-predicate operator)))
                (binary-reader (a b) left right
                               (if (or (eq a +null+) (eq b +null+)) +null+ (funcall predicate a b)))))
             ((:float4 :float8 :numeric)
              (let ((operation (if (eq type :numeric) #'sql-numeric-arithmetic #'sql-float-arithmetic)))
                (binary-reader (a b) left right
                               (if (or (eq a +null+) (eq b +null+)) +null+ (funcall operation operator a b)))))
             (otherwise
              (let ((arithmetic (sql-integer-arithmetic-operator operator)))
                (declare (inline sql-arith))
                ;; A literal width lets SBCL inline only the relevant bounds check.
                (macrolet ((checked-evaluator (width left right arithmetic)
                             `(binary-reader (a b) ,left ,right
                                             (sql-strict-let ((value (sql-arith operator a b ,arithmetic)))
                                               (pg.sql-runtime:check-sql-integer-width value ,width)))))
                  (ecase type
                    (:int2 (checked-evaluator :int2 left right arithmetic))
                    (:int4 (checked-evaluator :int4 left right arithmetic))
                    (:int8 (checked-evaluator :int8 left right arithmetic))))))))))
      (:concat
       (let ((left (compile-child (second expression)))
             (right (compile-child (third expression))))
         (values
          (lambda (arguments)
            (sql-strict-let ((a (funcall left arguments)) (b (funcall right arguments)))
              (sql-text-concat a b)))
          (when concat-length-p
            (lambda (arguments mode)
              (sql-strict-let ((a (funcall left arguments)) (b (funcall right arguments)))
                (native-concat-length a b mode :text))))))))))

(defun make-simple-sql-routine-evaluator
    (routine expression &optional (argument-layout :list) concat-length-p)
  (when expression
    (multiple-value-bind (evaluate measure)
        (make-simple-routine-expression-evaluator expression argument-layout concat-length-p)
      (let ((source (expr-type expression))
            (target (pg-routine-result-type routine)))
        (values
         ;; Integer arithmetic checks its result width at the operator boundary.
         ;; A text Var or literal can share storage and must be copied.
         (cond ((and (eq source target)
                     (member target '(:int2 :int4 :int8))
                     (eq (first expression) :binop))
                evaluate)
               ((and (member source '(:text :varchar))
                     (member (first expression) '(:parameter :const)))
                (lambda (arguments)
                  (sql-cast-value (copy-subquery-value (funcall evaluate arguments)) source target -1)))
               (t
                (lambda (arguments)
                  (sql-cast-value (funcall evaluate arguments) source target -1))))
         measure)))))

(defvar *select-routine-evaluator-cache* nil
  "Last scalar evaluator within one SELECT slice, or NIL outside a slice.")

(defun compile-cached-scalar-select (routine)
  "Preserve the first iterator interrupt check for newly admitted SELECTs.
Volatile calls poll inside their fresh snapshot. Plain stable calls have
always evaluated directly in the caller's snapshot."
  (multiple-value-bind (expression row-count)
      (prepare-simple-sql-routine-expression routine nil t)
    (let ((evaluate (make-simple-sql-routine-evaluator routine expression)))
      (if (and evaluate row-count (not (eq (pg-routine-volatility routine) :volatile)))
          (lambda (inputs)
            (check-for-interrupts)
            (funcall evaluate inputs))
          evaluate))))

(defun shared-simple-sql-routine-evaluator (routine table)
  (multiple-value-bind (cached present)
      (sb-thread:with-mutex (*parsed-routine-body-lock*)
        (gethash routine table))
    (if present cached
        (let ((evaluator
                (when (and (member (pg-routine-result-type routine) '(:int2 :int4 :int8 :text :varchar))
                           (every (lambda (type) (member type '(:int2 :int4 :int8 :text :varchar)))
                                  (pg-routine-argument-types routine)))
                  (handler-case (compile-cached-scalar-select routine)
                    (pg-error (e) (routine-planning-fallback e))))))
          (sb-thread:with-mutex (*parsed-routine-body-lock*)
            (setf (gethash routine table) evaluator))))))

(defun simple-sql-routine-evaluator (routine)
  (unless *statement-statistics-store*
    (let ((entry *select-routine-evaluator-cache*)
          (table *simple-sql-routine-evaluators*))
      (if (and (consp entry) (eq routine (first entry)) (eq table (second entry)))
          (cddr entry)
          (let ((evaluator (shared-simple-sql-routine-evaluator routine table)))
            (when entry
              (setf *select-routine-evaluator-cache* (list* routine table evaluator)))
            evaluator)))))

(declaim (inline simple-sql-routine-collation-p))

(defun simple-sql-routine-collation-p (input-collation)
  "The simple evaluator analyzes its body under the default collation."
  (or (null input-collation)
      (= input-collation (sql-type-collation-oid :text))))

(defun make-portal-unary-routine-evaluator (routine expression)
  "Bind a portal expression already analyzed under the caller's collation."
  (let ((types (pg-routine-argument-types routine)))
    (when (and (not *statement-statistics-store*)
               (not (eq (pg-routine-volatility routine) :volatile))
               (consp types) (null (rest types))
               (member (first types) '(:int2 :int4 :int8 :text :varchar))
               (member (pg-routine-result-type routine) '(:int2 :int4 :int8 :text :varchar)))
      (let ((concat-length-p (and (eq (pg-routine-volatility routine) :immutable)
                                  (eq (first expression) :concat)
                                  (eq (expr-type expression) :text)
                                  (eq (pg-routine-result-type routine) :text)))
            (strict-p (pg-routine-strict-p routine)))
        (multiple-value-bind (evaluate measure)
            (make-simple-sql-routine-evaluator routine expression :scalar concat-length-p)
          (when evaluate
            (flet ((call-checked (function value &optional mode)
                     (if (and strict-p (eq value +null+))
                         +null+
                         (progn
                           (check-sql-routine-call-depth)
                           (if mode (funcall function value mode) (funcall function value))))))
              (declare (inline call-checked))
              (values (lambda (value) (call-checked evaluate value))
                      (when measure
                        (lambda (value mode) (call-checked measure value mode)))))))))))

(defun evaluate-scalar-sql-routine (routine arguments input-collation)
  "Execute a scalar SQL function in the caller's statement and transaction."
  (when (and (pg-routine-strict-p routine) (find +null+ arguments))
    (return-from evaluate-scalar-sql-routine +null+))
  (check-sql-routine-call-depth)
  (let ((evaluator (when (and (not (pg-routine-procedure-p routine))
                              (simple-sql-routine-collation-p input-collation))
                     (simple-sql-routine-evaluator routine))))
    (when evaluator
      ;; Reuse the compiled expression, never the result or statement snapshot.
      (let ((inputs (if (listp arguments) arguments (coerce arguments 'list))))
        (return-from evaluate-scalar-sql-routine
          (if (eq (pg-routine-volatility routine) :volatile)
              (progn
                (detach-select-index-scans)
                (call-with-sql-routine-statement
                 routine (lambda ()
                           ;; Preserve the interrupt check at the first iterator pull.
                           (check-for-interrupts)
                           (funcall evaluator inputs))))
              (funcall evaluator inputs))))))
  (with-detached-select-index-scope
    (let* ((*plpgsql-execution-p* nil)
           (*sql-routine-call-depth* (1+ *sql-routine-call-depth*))
           (*sql-routine-parse-context* routine)
           (*sql-routine-input-collation* input-collation)
           (*query-parameter-types* (coerce (pg-routine-argument-types routine) 'vector))
           (*query-parameter-values* (coerce arguments 'vector))
           (*subquery-execution-active-p* nil)
           (statements (parsed-stored-routine-body routine)))
      (loop for (statement . rest) on statements
            for result-type = (unless (or rest (pg-routine-procedure-p routine)) (pg-routine-result-type routine))
            for value = (execute-sql-routine-statement routine statement result-type)
            unless rest return value))))

(defun observe-stored-routine-invocation (routine)
  "Schedule catalog acceptance after an invocation first compiles a stale descriptor.
The current invocation retains the descriptor it already selected. The next
lookup can then observe invalidations that reached the backend in the meantime.
Weak keys allow replaced descriptors to be collected."
  (when (and *backend* (not (eq routine (backend-last-invoked-routine-descriptor *backend*))))
    (setf (backend-last-invoked-routine-descriptor *backend*) routine)
    (let ((invoked (or (backend-invoked-routine-descriptors *backend*)
                       (setf (backend-invoked-routine-descriptors *backend*)
                             (make-hash-table :test #'eq :weakness :key)))))
      (unless (gethash routine invoked)
        (setf (gethash routine invoked) t)
        (when (and *use-portal-routine-catalog*
                   (backend-portal-routine-catalog *backend*)
                   (not (eq (backend-portal-routine-catalog *backend*)
                            (database-routines (current-database)))))
          (setf (backend-portal-routine-accept-pending-p *backend*) t))))))

(defun run-stored-plpgsql-routine (routine arguments input-collation &optional receive expected-record-fields borrow-result-rows-p result-wire-text-slots)
  (check-sql-routine-call-depth)
  (with-detached-select-index-scope
    (let ((*nonatomic-plpgsql-p* (and *nonatomic-plpgsql-p* (pg-routine-procedure-p routine)))
          (*sql-routine-call-depth* (1+ *sql-routine-call-depth*)))
      (run-plpgsql-block nil (select-plpgsql-routine-body routine)
                         routine arguments input-collation receive expected-record-fields borrow-result-rows-p
                         result-wire-text-slots))))

(defun evaluate-scalar-sql-record-routine (routine arguments input-collation expected-record-fields)
  "Use SQL's result projector, consuming just the first row of a scalar call."
  (let ((iterator (make-stored-routine-set-iterator routine arguments nil input-collation
                                                    expected-record-fields)))
    (unwind-protect
         (multiple-value-bind (row present-p) (sql-iterator-next iterator)
           (if present-p row +null+))
      (close-sql-iterator iterator))))

(defun evaluate-stored-scalar-routine (routine arguments &optional input-collation inlined-p expected-record-fields)
  (unless (or inlined-p (and (pg-routine-strict-p routine) (find +null+ arguments)))
    (observe-stored-routine-invocation routine))
  (ecase (pg-routine-language routine)
    (:sql
     (let ((*nonatomic-plpgsql-p* nil))
       (if (eq (pg-routine-result-type routine) :record)
           (evaluate-scalar-sql-record-routine routine arguments input-collation expected-record-fields)
           (evaluate-scalar-sql-routine routine arguments input-collation))))
    (:plpgsql
     (when (and (pg-routine-strict-p routine) (find +null+ arguments))
       (return-from evaluate-stored-scalar-routine +null+))
     (let ((value (run-stored-plpgsql-routine routine arguments input-collation)))
       (cond ((and (eq value +null+) (pg-routine-result-row-type-oid routine)) +null+)
             (expected-record-fields (normalize-plpgsql-record-result value expected-record-fields))
             ((pg-routine-result-row-type-oid routine)
              (normalize-plpgsql-record-result value (routine-result-fields routine)))
             (t value))))))

(defun procedure-call-candidate (routine)
  "Present all formal slots to CALL lookup while leaving catalog identity input-only."
  (if (pg-routine-parameter-modes routine)
      (let ((candidate (copy-pg-routine routine))
            (declarations (procedure-parameter-declarations routine)))
        (setf (pg-routine-argument-names candidate) (mapcar #'first declarations)
              (pg-routine-argument-types candidate) (mapcar #'second declarations)
              (pg-routine-argument-defaults candidate) (mapcar #'fourth declarations))
        candidate)
      routine))

(defun bind-procedure-call-arguments (call routine)
  "Keep catalog identity and inputs, returning writable static PL/pgSQL outputs separately."
  (if (pg-routine-parameter-modes routine)
      (let ((inputs nil) (output-variables nil))
        (loop for expression in (third call)
              for (name nil mode) in (procedure-parameter-declarations routine)
              for position from 1
              do (unless (eq mode :out) (push expression inputs))
                 (when (and *plpgsql-call-destinations* (member mode '(:out :inout)))
                   (let ((variable (plpgsql-call-destination expression)))
                     (unless variable
                       (if name
                           (ereport "42601" "procedure parameter \"~a\" is an output parameter but corresponding argument is not writable" name)
                           (ereport "42601" "procedure parameter ~d is an output parameter but corresponding argument is not writable" position)))
                     (when (plpgsql-variable-constant-p variable)
                       (ereport "22005" "variable \"~a\" is declared CONSTANT" (plpgsql-variable-name variable)))
                     (push variable output-variables))))
        (setf (third call) (nreverse inputs)
              (getf (cdddr call) :routine-signature) (pg-routine-signature routine))
        (values call (nreverse output-variables)))
      call))

(defun analyze-call-statement (ast &optional bound-routine)
  "Bind arguments in the caller's scope and resolve the selected routine before checking its kind."
  (let* ((*analyzing-call-arguments-p* t)
         (*select-sublinks-allowed-p* nil)
         (*select-set-functions-allowed-p* nil)
         (*select-aggregate-analysis* nil)
         (*select-window-functions* nil)
         (reference (getf ast :name))
         (name (sql-relation-base-name reference))
         (schema (when (sql-relation-name-p reference) (sql-relation-name-schema reference)))
         (arguments (getf ast :arguments))
         (arity (length arguments))
         (stored (if bound-routine (list bound-routine) (stored-routine-candidates name schema arity t)))
         (outputs-p (some #'pg-routine-parameter-modes stored))
         (candidates (if outputs-p (mapcar #'procedure-call-candidate stored) stored))
         (variadic (getf ast :variadic))
         (options (list :schema schema :procedure-call t :variadic variadic))
         (native (visible-native-call-candidates
                  (append (visible-native-scalar-family name *scalar-builtin-descriptors*)
                          (if (native-call-namespace-overrides-p)
                              (native-aggregate-window-catalog-candidates name arity)
                              (aggregate-call-candidates name arity)))
                  schema))
         (native-defaults (visible-native-call-candidates
                           (visible-native-scalar-family name *native-default-call-candidates*) schema)))
    (when (> arity +max-routine-input-arguments+)
      (check-function-call-arity (list :func name arguments) nil))
    (when (and schema (not (sql-namespace-oid schema)))
      (ereport "3F000" "schema ~s does not exist" schema))
    (let ((call
            (cond
              (bound-routine (analyze-stored-routine-call name arguments nil candidates options))
              ((some (lambda (argument) (eq (first argument) :named-arg)) arguments)
               (rank-mixed-named-routines name arguments nil candidates native options))
              ((or native native-defaults)
               (let ((signatures (positional-native-overload-signatures
                                  (append native native-defaults) arity variadic)))
                 (multiple-value-bind (visible-stored visible-native)
                     (visible-positional-routine-overloads candidates (mapcar #'car signatures)
                                                           arity schema variadic)
                   (rank-mixed-positional-routines name arguments nil visible-stored visible-native options))))
              (t (analyze-stored-routine-call name arguments nil candidates options)))))
      (if outputs-p
          (let ((routine (find (getf (cdddr call) :routine-oid) stored :key #'pg-routine-oid)))
            (multiple-value-bind (call output-variables) (bind-procedure-call-arguments call routine)
              (values call output-variables routine)))
          call))))

(defun prepare-call-statement (ast &optional static-plpgsql-p)
  "Keep admitted routine bindings across unrelated overload additions."
  (with-write-lock
    (refresh-prepared-routine-bindings)
    (let* ((calls (when *prepared-routine-bindings*
                    (prepared-routine-bindings-calls *prepared-routine-bindings*)))
           (bound (and calls (gethash ast calls)))
           (*plpgsql-call-destinations* (when static-plpgsql-p (make-hash-table :test #'eq))))
      (multiple-value-bind (call output-variables) (analyze-call-statement ast bound)
        (when (and *prepared-routine-bindings* (not bound))
          (record-prepared-routine-selection ast (lookup-stored-routine-for-call call)))
        (values call output-variables)))))

(defvar *call-result-format-codes* nil)
(defvar *call-result-column-check* nil)

(defvar *call-suspend-result-p* nil)

(defun procedure-result-targets (fields)
  (loop for (name type) in fields for index from 1
        collect (list :name (or name (format nil "column~d" index))
                      :type type :typmod -1 :table-oid 0 :attnum 0)))

(defun invoke-call-statement (ast &optional caller plpgsql-context prepared-call call-parameter-values)
  "Invoke a procedure within the caller's transaction and return its optional result row."
  (unless (eq plpgsql-context :return-query)
    (check-procedural-utility-volatility caller "CALL"))
  (multiple-value-bind (call output-variables bound-p)
      (let ((bound-call (getf ast :bound-call)))
        (cond (bound-call (values bound-call nil t))
              (prepared-call prepared-call)
              (t (prepare-call-statement ast (eq plpgsql-context :static)))))
    (let* ((routine (if bound-p
                        (let ((oid (getf (cdddr call) :routine-oid)))
                          (or (sql-routine-by-oid oid)
                              (ereport "XX000" "cache lookup failed for function ~d" oid)))
                        (lookup-stored-routine-for-call call)))
           (fields (pg-routine-result-fields routine))
           (targets (procedure-result-targets fields)))
      (when (eq plpgsql-context :return-query)
        ;; SPI requires a result descriptor before checking read-only mode.
        (unless fields
          (ereport "42601" "CALL query does not return tuples"))
        (check-procedural-utility-volatility caller "CALL"))
      (when (and fields caller (null plpgsql-context))
        (ereport "0A000" "calling procedures with output arguments is not supported in SQL functions"))
      (when *call-result-column-check*
        (funcall *call-result-column-check* (mapcar #'target->result-column targets)))
      (let* ((*prepared-routine-bindings* nil)
             (*prepared-coercions* nil)
             (*record-prepared-coercions-p* nil)
             (*call-result-column-check* nil)
             (*call-result-format-codes* nil)
             (arguments (let ((*bound-call-operand-p* bound-p)
                              (*query-parameter-values* (or call-parameter-values *query-parameter-values*))
                              (*nonatomic-plpgsql-p* nil))
                          (mapcar (lambda (argument) (eval-expr argument nil)) (third call))))
             (*nonatomic-plpgsql-p*
               (and *nonatomic-plpgsql-p*
                    (or (eq plpgsql-context :static)
                        (and (null caller) (null plpgsql-context)))
                    (zerop *plpgsql-subtransaction-depth*)))
             (result (evaluate-stored-scalar-routine routine arguments (getf (cdddr call) :routine-input-collation)
                                                     nil (when (eq :sql (pg-routine-language routine)) fields))))
        (when fields
          (when (eq result +null+) (ereport "XX000" "procedure returned null record"))
          (let ((row (sql-record-values result)))
            (when output-variables
              (assign-plpgsql-select-row output-variables row targets))
            (values row targets)))))))

(defun exec-call (stream ast)
  (let ((segment *plpgsql-transaction-segment*))
    (multiple-value-bind (row targets) (invoke-call-statement ast)
      (when targets
        (unless *call-result-format-codes*
          (send-row-description stream (mapcar #'target->result-column targets)))
        (let ((*select-result-formats* *call-result-format-codes*))
          (flet ((send-row () (send-select-data-row stream row targets)))
            (if (= segment *plpgsql-transaction-segment*)
                (send-row)
                (call-with-fresh-routine-snapshot #'send-row)))))
      (if *call-suspend-result-p*
          (suspend-extended-portal stream)
          (send-command-complete stream "CALL")))))

(defun missing-sql-record-result ()
  (ereport "42P13" "return type mismatch in function declared to return record"
           :detail "Function's final statement must be SELECT or INSERT/UPDATE/DELETE/MERGE RETURNING."))

(defun routine-set-source-types (targets routine &optional expected-record-fields)
  (let ((fields (pg-routine-result-fields routine))
        (types (mapcar (lambda (target) (getf target :type)) targets)))
    (cond
      (expected-record-fields
       (let ((message (if (pg-routine-result-row-type-oid routine)
                          (format nil "return type mismatch in function declared to return ~a"
                                  (sql-named-row-type-output (pg-routine-result-row-type-oid routine)))
                          "return type mismatch in function declared to return record")))
         (loop for source in types
               for (nil type) in expected-record-fields
               for position from 1
               unless (sql-assignment-coercion-p source type)
                 do (ereport "42P13" "~a" message
                             :detail (format nil "Final statement returns ~a instead of ~a at column ~d."
                                             (sql-type-display-name source)
                                             (sql-type-display-name type) position)))
         (unless (= (length types) (length expected-record-fields))
           (ereport "42P13" "~a" message
                    :detail (if (> (length types) (length expected-record-fields))
                                "Final statement returns too many columns."
                                "Final statement returns too few columns."))))
       types)
      ((rest fields)
       (unless (and (= (length types) (length fields))
                    (every (lambda (source field) (sql-assignment-coercion-p source (second field)))
                           types fields))
         (ereport "42P13" "return type mismatch in function declared to return a table"))
       types)
      ((eq (pg-routine-result-type routine) :record)
       (unless targets
         (missing-sql-record-result))
       types)
      (t (list (scalar-routine-source-type targets (pg-routine-result-type routine)))))))

(defun coerce-sql-routine-packed-record (value fields)
  "Check a composite result's descriptor without assignment-casting its attributes."
  (cond
    ((null fields) (copy-subquery-value value))
    ((eq value +null+)
     (make-sql-record :fields fields :values (make-array (length fields) :initial-element +null+)))
    (t
     (let ((actual (sql-record-fields value))
           (message "function return row and query-specified return row do not match"))
       (unless (= (length actual) (length fields))
         (ereport "42804" "~a" message
                  :detail (format nil "Returned row contains ~d attribute~:p, but query expects ~d."
                                  (length actual) (length fields))))
       ;; The executor matches packed rows by binary type, independently of typmods.
       (loop for (nil source) in actual
             for (nil type) in fields
             for position from 1
             unless (or (eq source type)
                        (loop for (nil from to nil context method) in +sql-builtin-casts+
                                thereis (and (eq source from) (eq type to)
                                             (char= context #\i) (char= method #\b))))
               do (ereport "42804" "~a" message
                           :detail (format nil "Returned type ~a at ordinal position ~d, but query expects ~a."
                                           (sql-type-display-name source)
                                           position (sql-type-display-name type))))
       (make-sql-record :fields fields :values (copy-subquery-value (sql-record-values value)))))))

(defun packed-routine-result-p (routine targets)
  "Recognize a single already-composite result before matching individual attributes."
  (and targets (null (rest targets)) (eq (getf (first targets) :type) :record)
       (let ((oid (pg-routine-result-row-type-oid routine)))
         (if oid
             (eql oid (expression-named-row-type-oid (getf (first targets) :expr)))
             (and (eq (pg-routine-result-type routine) :record)
                  (null (pg-routine-result-fields routine)))))))

(defun make-routine-set-projector (targets routine expected-record-fields)
  "Prepare a projector for the final SQL statement's result descriptor."
  (let* ((result-type (pg-routine-result-type routine))
         (declared (pg-routine-result-fields routine)))
    (when (packed-routine-result-p routine targets)
      (return-from make-routine-set-projector
        (lambda (row) (coerce-sql-routine-packed-record (aref row 0) expected-record-fields))))
    (let ((types (routine-set-source-types targets routine expected-record-fields)))
      (if (eq result-type :record)
          (let ((fields (or expected-record-fields declared
                            (mapcar (lambda (target)
                                      (list (getf target :name) (getf target :type) (getf target :typmod)))
                                    targets))))
            (lambda (row)
              (make-sql-record
               :fields fields
               :values (map 'vector
                            (lambda (value source field)
                              (let ((target (second field))
                                    (typmod (or (third field) -1))
                                    (value (copy-subquery-value value)))
                                (if (minusp typmod)
                                    (sql-cast-value value source target typmod)
                                    (coerce-dml-assignment-value value source target typmod))))
                            row types fields))))
          (let ((source (first types)))
            (lambda (row) (sql-cast-value (copy-subquery-value (aref row 0)) source result-type -1)))))))

(defun prepare-routine-set-query (owner routine statements expected-record-fields)
  "Run preceding statements, then register the final SELECT for resumable pulls."
  (call-with-query-execution-owner
   owner
   (lambda ()
     (loop for (statement . rest) on statements while rest
           do (let ((*subquery-execution-active-p* nil))
                (execute-sql-routine-statement routine statement nil)))
     ;; The owner retains this snapshot across pulls. Prior statements
     ;; have already taken effect and must never be repeated on retry.
     (let ((*fresh-routine-statement-p* nil))
       (with-admitted-routine-select (plan targets relations) (plan-select-query (car (last statements)))
         (when (eq (pg-routine-volatility routine) :volatile)
           (let ((outer-snapshot (backend-snapshot *backend*))
                 (*statement-snapshot-override* nil))
             (unwind-protect
                  (query-execution-owner-acquire-snapshot
                   owner (lambda (registration) (statement-start registration t)))
               (setf (backend-snapshot *backend*) outer-snapshot))))
         (setf (query-execution-owner-binding owner '*subquery-registered-relations*) relations)
         (retain-query-plan-executor-tables plan relations)
         (values plan (make-routine-set-projector targets routine expected-record-fields)
                 (null (query-plan-index-relfilenodes plan relations))))))))

(defun call-with-routine-set-scan (owner plan no-index-leases-p suspendable-p function)
  "Run a scan in its body owner; detach only when returning a suspended row."
  (declare (dynamic-extent function))
  (detach-select-index-scans)
  (call-with-query-execution-owner
   owner
   (lambda ()
     (let ((relations *subquery-registered-relations*)
           (*select-can-suspend-p* (or *select-can-suspend-p* suspendable-p)))
       (call-with-select-index-lease-domain
        (unless no-index-leases-p (query-plan-index-relfilenodes plan relations))
        (lambda ()
          (let ((*iterator-index-scan-domain-p* t)
                (suspended-p nil))
            (unwind-protect
                 (multiple-value-bind (value present) (funcall function relations)
                   (when (and suspendable-p present)
                     (detach-select-index-scans)
                     (setf suspended-p t))
                   (values value present))
              (unless suspended-p
                ;; Close active borrowed scans before unwinding their lease group.
                (sb-sys:without-interrupts
                  (unwind-protect
                       (sb-sys:with-local-interrupts (close-query-execution-owner owner))
                    (setf *select-index-scans*
                          (delete-if #'select-index-scan-borrowed-lease-p
                                     *select-index-scans*)))))))))))))

(defun make-routine-set-row-reader (plan project)
  "Create the one-row reader retained by a target-list routine."
  (let ((iterator nil))
    (lambda (relations)
      (unless iterator
        (setf iterator (make-resumable-query-plan-iterator plan relations :projected-only-p t)))
      (multiple-value-bind (row present) (sql-iterator-next iterator)
        (when present
          (values (funcall project (car row)) t))))))

(defun drain-routine-set (owner plan project no-index-leases-p receive)
  "Finish a FROM routine with one active scan, emitting each detached row immediately."
  (call-with-routine-set-scan
   owner plan no-index-leases-p nil
   (lambda (relations)
     (map-sql-iterator
      (make-resumable-query-plan-iterator plan relations :projected-only-p t)
      (lambda (row)
        (funcall receive (funcall project (car row)))
        nil))))
  ;; The old source iterator retried pending cleanup after EOF. The caller's
  ;; index leases are unrelated to the body once its lease domain has exited.
  (when (eq (query-execution-owner-state owner) :cleanup-pending)
    (let ((*btree-read-leases* nil))
      (close-query-execution-owner owner))))

(defun make-sql-routine-dml-set-iterator (routine statements executor expected-record-fields)
  "Complete mutations eagerly, then drain RETURNING rows from the spillable store."
  (unless (eq (pg-routine-volatility routine) :volatile)
    (ereport "0A000" "write statements are not allowed in a non-volatile function"))
  (loop for (statement . rest) on statements while rest
        do (execute-sql-routine-statement routine statement nil))
  (let ((final (car (last statements)))
        (project nil))
    (when (and (eq (pg-routine-result-type routine) :record)
               (null (pg-routine-result-fields routine)))
      ;; Validate the caller's descriptor before running a mutation. The
      ;; materializer owns and discards partially accumulated rows on error.
      (return-from make-sql-routine-dml-set-iterator
        (materialize-routine-set
         (lambda (receive)
           (call-with-sql-routine-statement
            routine
            (lambda ()
              (call-with-routine-dml-returning
               executor final
               :live-receiver
               (lambda (row targets)
                 (if row
                     (funcall receive (funcall project row))
                     (setf project
                           (make-routine-set-projector targets routine expected-record-fields)))))))))))
    (let ((store nil) (complete nil))
      (unwind-protect
           (progn
             (call-with-sql-routine-statement
              routine
              (lambda ()
                (call-with-routine-dml-returning
                 executor final
                 :receiver
                 (lambda (spool targets tag count)
                   (declare (ignore tag count))
                   (unless project (make-routine-set-projector targets routine nil))
                   (sb-sys:without-interrupts
                     (setf store (adopt-sealed-query-row-spool spool))))
                 :projector
                 (lambda (row targets)
                   (unless project
                     (setf project (make-routine-set-projector targets routine nil)))
                   (vector (funcall project row))))))
             (unless store
               (ereport "42P13" "final statement must return rows"))
             (let ((reader (make-query-replay-reader store)))
               (prog1
                   (make-sql-iterator
                    (lambda ()
                      (multiple-value-bind (row present) (sql-iterator-next reader)
                        (when present
                          (values (aref row 0) t))))
                    (lambda () (close-query-replay-store store)))
                 (setf complete t))))
        (when (and store (not complete)) (close-query-replay-store store))))))

(defun make-stored-routine-set-iterator (routine arguments &optional materialize-p input-collation expected-record-fields record-values-only-p wire-text-slots)
  "Prepare a stored routine for target-list pulls or FROM materialization.
The second value is true when a FROM scan receives fixed row vectors."
  (when (and (pg-routine-strict-p routine) (find +null+ arguments))
    (return-from make-stored-routine-set-iterator
      (make-sql-iterator (lambda () (values nil nil)))))
  (when (and (null expected-record-fields) (pg-routine-result-row-type-oid routine))
    (setf expected-record-fields (routine-result-fields routine)))
  (when (eq (pg-routine-language routine) :plpgsql)
    (when (and (eq (pg-routine-result-type routine) :record)
               (null (pg-routine-result-fields routine))
               (null expected-record-fields))
      (ereport "0A000" "materialize mode required, but it is not allowed in this context"))
    (return-from make-stored-routine-set-iterator
      (let* ((record-fields (when (eq (pg-routine-result-type routine) :record)
                              (or expected-record-fields (pg-routine-result-fields routine))))
             (vectors-p (and record-fields record-values-only-p))
             ;; WITH ORDINALITY adds an outer slot after materialization.
             (result-wire-text-slots (when (and vectors-p wire-text-slots
                                                (= (length wire-text-slots) (length record-fields)))
                                       wire-text-slots)))
        (values (materialize-routine-set
                 (lambda (receive)
                   (run-stored-plpgsql-routine routine arguments input-collation receive
                                               expected-record-fields (not (null record-fields))
                                               result-wire-text-slots))
                 :record-fields record-fields :record-values-only-p vectors-p
                 :wire-text-slots result-wire-text-slots)
                vectors-p))))
  (check-sql-routine-call-depth)
  (let* ((*sql-routine-input-collation* input-collation)
         (statements (parsed-stored-routine-body routine))
         (depth (1+ *sql-routine-call-depth*)))
    (detach-select-index-scans)
    (let* ((final (car (last statements)))
           (executor (scalar-routine-dml-executor final)))
      (when executor
        (unless (getf final :returning)
          (ereport "42P13" "final statement must return rows"))
        (let ((*plpgsql-execution-p* nil)
              (*select-index-scans* nil)
              (*select-index-lease-domain* nil)
              (*select-index-lease-groups* nil)
              (*sql-routine-parse-context* routine)
              (*sql-routine-call-depth* depth)
              (*query-parameter-types* (coerce (pg-routine-argument-types routine) 'vector))
              (*query-parameter-values* (coerce arguments 'vector))
              (*subquery-execution-active-p* nil)
              (*datum-origin-capture* nil))
          (return-from make-stored-routine-set-iterator
            (make-sql-routine-dml-set-iterator routine statements executor expected-record-fields)))))
    (let ((owner nil) (complete nil))
      (unwind-protect
           (progn
             (setf owner
                   (make-query-execution-owner
                    :bindings
                    (list (cons '*query-parameter-types* (coerce (pg-routine-argument-types routine) 'vector))
                          (cons '*query-parameter-values* (coerce arguments 'vector))
                          (cons '*datum-origin-capture* nil))))
             (unless (eq (pg-routine-volatility routine) :volatile)
               (query-execution-owner-pin-snapshot owner *current-snapshot*))
             (let ((*plpgsql-execution-p* nil)
                   (*sql-routine-parse-context* routine)
                   (*sql-routine-call-depth* depth))
               (multiple-value-bind (plan project no-index-leases-p)
                   (prepare-routine-set-query owner routine statements expected-record-fields)
                 (when materialize-p
                   (return-from make-stored-routine-set-iterator
                     (prog1
                         (materialize-routine-set
                          (lambda (receive)
                            (drain-routine-set owner plan project no-index-leases-p receive)))
                       (setf complete t))))
                 (let ((read-row (make-routine-set-row-reader plan project)))
                   (prog1
                       (make-sql-iterator
                        (lambda ()
                          (let ((*sql-routine-input-collation* input-collation)
                                (*plpgsql-execution-p* nil)
                                (*sql-routine-parse-context* routine)
                                (*sql-routine-call-depth* depth))
                            (call-with-routine-set-scan owner plan no-index-leases-p t read-row)))
                        (lambda ()
                          ;; A suspended body has detached its own scans. The
                          ;; caller can hold unrelated leases when it closes it.
                          (let ((*btree-read-leases* nil))
                            (close-query-execution-owner owner))))
                     (setf complete t))))))
        (when (and owner (not complete))
          (let ((*btree-read-leases* nil))
            (close-query-execution-owner owner)))))))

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

(defmacro do-visible-catalog-relations ((var database kind) &body body)
  "Iterate over visible catalog relations of KIND in DATABASE, binding each item to VAR."
  (let ((key (gensym "KEY")))
    `(catalog-map-visible-relations
      (lambda (,key ,var)
        (declare (ignore ,key))
        ,@body)
      ,database ,kind)))

(defun routine-dependents (transaction roots)
  "Find routines outside ROOTS that transitively depend on their callees."
  (when roots
    (let ((edges (make-hash-table :test #'eql))
          (seen (make-hash-table :test #'eql))
          (pending (copy-list roots))
          (result nil))
      (do-visible-catalog-relations (routine (catalog-transaction-database transaction) :routine)
        (map-routine-dependency-oids
         (lambda (oid) (pushnew routine (gethash oid edges))) routine))
      (dolist (root roots) (setf (gethash (pg-routine-oid root) seen) t))
      (loop for routine = (pop pending)
            while routine
            do (dolist (dependent (gethash (pg-routine-oid routine) edges))
                 (let ((oid (pg-routine-oid dependent)))
                   (unless (gethash oid seen)
                     (setf (gethash oid seen) t)
                     (push dependent pending)
                     (push dependent result)))))
      (nreverse result))))

(defun table-expression-dependency (table matches sequence-names)
  "Collect matching defaults and checks from one exact descriptor."
  (let ((defaults (loop for column across (pg-class-columns table)
                        unless (pg-column-dropped-p column)
                          when (or (member (pg-column-default-sequence-name column) sequence-names :test #'equal)
                                   (funcall matches (pg-column-default-expression column)))
                            collect column))
        (checks (remove-if-not (lambda (check) (funcall matches (getf check :expression)))
                               (pg-class-checks table))))
    (when (or defaults checks)
      (list table defaults checks (pg-class-columns table) (pg-class-checks table)))))

(defun collect-table-expression-dependencies (database matches &optional sequence-names)
  "Collect matching defaults and checks with their observed descriptor vectors."
  (let ((dependencies nil))
    (do-visible-catalog-relations (table database :table)
      (let ((dependency (table-expression-dependency table matches sequence-names)))
        (when dependency (push dependency dependencies))))
    dependencies))

(defun dropped-relation-row-types (roots)
  "Collect nominal types once per drop pass, skipping index-only drops."
  (loop for root in roots
        when (and (pg-class-p root) (pg-class-row-type-oid root))
          collect (pg-class-row-type-oid root)))

(defun check-stored-regclass-drop-dependencies (database roots)
  "Reject a relation drop while persistent scalar expressions retain its identity."
  (unless roots (return-from check-stored-regclass-drop-dependencies))
  (let ((row-types (dropped-relation-row-types roots))
        (oids (mapcar (lambda (root)
                        (etypecase root
                          (pg-class (pg-class-oid root))
                          (pg-index (pg-index-oid root))))
                      roots)))
    (flet ((matches-oid (oid) (member oid oids :test #'eql)))
      (do-visible-catalog-relations (routine database :routine)
        (when (or (member (pg-routine-result-row-type-oid routine) row-types)
                  (catalog-sql-routine-body-relation-matches-p routine #'matches-oid))
          (ereport "2BP01" "function ~s depends on the relation" (pg-routine-name routine)))
        (when (catalog-routine-relation-matches-p routine #'matches-oid)
          (ereport "2BP01" "an argument default of function ~s depends on the relation"
                   (pg-routine-name routine))))
      (let ((dependency
              (find-if-not (lambda (entry) (member (first entry) roots))
                           (collect-table-expression-dependencies
                            database (lambda (expression)
                                       (catalog-stored-expression-relation-matches-p
                                        expression #'matches-oid))))))
        (when dependency
          (ereport "2BP01" "stored expressions on table ~s depend on the relation"
                   (pg-class-name (first dependency))))))))

(defun table-expression-drop-dependencies (transaction routines)
  "Return bound defaults and checks using the routines."
  (when routines
    (let ((oids (mapcar #'pg-routine-oid routines)))
      (collect-table-expression-dependencies
       (catalog-transaction-database transaction)
       (lambda (expression) (catalog-expression-uses-routine-p expression oids))))))

(defun remove-dependent-table-expressions (table defaults checks)
  "Copy a descriptor without the specified defaults and checks."
  (let* ((replacement (copy-pg-class table))
         (columns (copy-seq (pg-class-columns table))))
    (dolist (column defaults)
      (let ((copy (copy-pg-column column)))
        (setf (pg-column-default-expression copy) nil
              (pg-column-default-sequence-name copy) nil
              (pg-column-default-sql copy) nil
              (aref columns (1- (pg-column-attnum column))) copy)))
    (setf (pg-class-columns replacement) columns
          (pg-class-checks replacement)
          (remove-if (lambda (check) (member check checks)) (pg-class-checks table)))
    replacement))

(defun stage-dependent-table-expression-drop (transaction dependency)
  "Remove the cooked expressions while preserving the table and missing datums."
  (destructuring-bind (table defaults checks observed-columns observed-checks) dependency
    (ensure-current-table table)
    (unless (and (eq observed-columns (pg-class-columns table))
                 (eq observed-checks (pg-class-checks table)))
      (ereport "40001" "stored expressions on table ~s changed during cascade planning"
               (pg-class-name table)))
    (catalog-transaction-stage transaction :table (pg-class-name table)
                               (remove-dependent-table-expressions table defaults checks))))

(defun routine-dependent-views (transaction routines)
  "Find view roots that directly depend on a routine in the drop set."
  (let ((oids (mapcar #'pg-routine-oid routines))
        (views nil))
    (when oids
      (do-visible-catalog-relations (table (catalog-transaction-database transaction) :table)
        (let ((definition (pg-class-view-definition table)))
          (when (and definition
                     (intersection oids (pg-view-definition-routine-dependencies definition)
                                   :test #'eql))
            (push table views)))))
    views))

(defun stage-cascade-view-roots (transaction views)
  "Stage the direct view roots and every view depending on them."
  (when views
    (stage-dependent-view-drops transaction views t)
    (dolist (view views)
      (catalog-transaction-stage transaction :table (pg-class-name view) nil))))

(defun cascade-expression-matches-p (expression routine-oids relation-oids)
  (or (and routine-oids (catalog-expression-uses-routine-p expression routine-oids))
      (and relation-oids
           (catalog-stored-expression-relation-matches-p
            expression (lambda (oid) (member oid relation-oids :test #'eql))))))

(defun routine-dependent-indexes (transaction routines)
  "Collect visible indexes that retain any exact routine OID in ROUTINES."
  (when routines
    (let ((oids (mapcar #'pg-routine-oid routines))
          (indexes nil))
      (maphash (lambda (name index)
                 (declare (ignore name))
                 (when (block matches
                         (map-index-expression-routine-oids
                          (lambda (oid)
                            (when (member oid oids :test #'eql)
                              (return-from matches t)))
                          index)
                         nil)
                   (push index indexes)))
               (catalog-transaction-merged-name-map transaction :index))
      indexes)))

(defun cascade-index-relation-locks (indexes)
  "Resolve index and owning heap lock targets while the catalog is stable."
  (drop-index-relation-lock-set
   (mapcar (lambda (index) (cons (pg-index-name index) index)) indexes)
   #'find-table-by-oid))

(defun stage-routine-dependent-index-drops (transaction indexes)
  "Retire the exact locked indexes identified by the cascade."
  (dolist (index indexes)
    (let* ((name (pg-index-name index))
           (table (find-table-by-oid (pg-index-table-oid index))))
      (unless (and (eq index (catalog-transaction-lookup transaction :index name))
                   table
                   (transaction-held-relation-lock-p (pg-index-relfilenode index) *backend*)
                   (transaction-held-relation-lock-p (pg-class-relfilenode table) *backend*))
        (ereport "40001" "index ~s changed during routine cascade planning" name))
      (when (pg-index-constraint-p index)
        (ereport "2BP01" "cannot drop index ~s because a table constraint requires it" name))
      (check-table-not-in-use table "DROP INDEX")
      (catalog-transaction-stage transaction :index name nil))))

(defun plan-stored-regclass-cascade (transaction roots &key routine-roots view-roots sequence-names)
  "Collect the transitive effects of dropping relations, views, and routines."
  (let* ((database (catalog-transaction-database transaction))
         (relations (catalog-transaction-merged-name-map transaction :table))
         (oids (append (mapcar (lambda (root)
                                 (etypecase root
                                   (pg-class (pg-class-oid root))
                                   (pg-index (pg-index-oid root))))
                               roots)
                       (mapcar #'pg-class-oid view-roots)))
         (routines (copy-list routine-roots))
         (views (copy-list view-roots))
         (indexes nil))
    (loop
      (let ((row-types (append (dropped-relation-row-types roots) (dropped-relation-row-types views)))
            (previous-count (+ (length oids) (length routines))))
        (dolist (oid oids)
          (dolist (view (dependent-views relations oid))
            (unless (member (pg-class-oid view) oids)
              (push (pg-class-oid view) oids)
              (push view views))))
        (do-visible-catalog-relations (routine database :routine)
          (when (or (member (pg-routine-result-row-type-oid routine) row-types)
                    (catalog-sql-routine-body-relation-matches-p routine (lambda (oid) (member oid oids)))
                    (catalog-routine-relation-matches-p routine (lambda (oid) (member oid oids))))
            (pushnew routine routines)))
        (dolist (routine (routine-dependents transaction routines))
          (pushnew routine routines))
        (dolist (view (routine-dependent-views transaction routines))
          (unless (member (pg-class-oid view) oids)
            (push (pg-class-oid view) oids)
            (push view views)))
        (dolist (index (routine-dependent-indexes transaction routines))
          (unless (or (member (pg-index-oid index) oids)
                      (member (pg-index-table-oid index) oids))
            (push (pg-index-oid index) oids)
            (push index indexes)))
        (when (= previous-count (+ (length oids) (length routines)))
          (return))))
    (let ((routine-oids (mapcar #'pg-routine-oid routines)))
      (values routines views
              (remove-if
               (lambda (dependency) (member (pg-class-oid (first dependency)) oids))
               (collect-table-expression-dependencies
                database
                (lambda (expression)
                  (or (cascade-expression-matches-p expression routine-oids oids)
                      (and sequence-names
                           (intersection sequence-names
                                         (catalog-expression-sequence-names expression :static-only-p t)
                                         :test #'string=))))
                sequence-names))
              (remove-if (lambda (index) (member (pg-index-table-oid index) oids)) indexes)))))

(defun stage-cascade-dependent-drops (transaction routines views expressions indexes)
  "Stage view, index, table expression, and routine drops for a cascade."
  (stage-cascade-view-roots transaction views)
  (stage-routine-dependent-index-drops transaction indexes)
  (dolist (dependency expressions)
    (stage-dependent-table-expression-drop transaction dependency))
  (dolist (routine routines)
    (catalog-transaction-stage transaction :routine (pg-routine-signature routine) nil)))

(defun stage-stored-regclass-cascade (transaction routines views expressions &optional indexes)
  "Publish the planned dependent drops with the relation's catalog transaction."
  (when (or routines expressions indexes)
    (when (or *applying-transaction-ddl* (catalog-transaction-capture-ddl-p transaction))
      (ereport "0A000" "stored expression cascade is unsupported during logical capture"))
    (ensure-current-cascade-routines routines)
    (dolist (view views) (ensure-current-table view))
    (stage-cascade-dependent-drops transaction routines views expressions indexes)))

(defun routines-dependent-on-column (database oid attnum)
  "Find visible routines with a bound reference to one attribute."
  (let ((routines nil))
    (do-visible-catalog-relations (routine database :routine)
      (let ((body (pg-routine-sql-body routine)))
        (when (and body
                   (some (lambda (attribute)
                           (and (eql oid (first attribute)) (eql attnum (second attribute))))
                         (pg-sql-routine-body-attribute-dependencies body)))
          (push routine routines))))
    routines))

(defun plan-bound-column-cascade (transaction table attnum routine-roots indexes)
  "Plan a column cascade without including the surviving table as a drop root."
  (let ((view-roots (dependent-views (catalog-transaction-merged-name-map transaction :table)
                                     (pg-class-oid table) attnum)))
    (when (or routine-roots view-roots indexes)
      (plan-stored-regclass-cascade transaction indexes :routine-roots routine-roots :view-roots view-roots))))

(defun stage-routine-column-drop-dependencies (transaction table column cascade-p indexes)
  "Stage routine and view cascades while keeping local edits on the detached table."
  (let* ((database (catalog-transaction-database transaction))
         (oid (pg-class-oid table))
         (attnum (pg-column-attnum column))
         (routine-roots (routines-dependent-on-column database oid attnum)))
    (unless cascade-p
      (when routine-roots
        (ereport "2BP01" "cannot drop column ~a of table ~a because other objects depend on it"
                 (pg-column-name column) (pg-class-name table)))
      (check-stored-regclass-drop-dependencies database indexes)
      (return-from stage-routine-column-drop-dependencies table))
    (multiple-value-bind (routines views expressions dependent-indexes)
        (plan-bound-column-cascade transaction table attnum routine-roots indexes)
      (unless (or routines views expressions dependent-indexes)
        (return-from stage-routine-column-drop-dependencies table))
      (let* ((remote (remove oid expressions :key (lambda (entry) (pg-class-oid (first entry)))))
             (routine-oids (mapcar #'pg-routine-oid routines))
             (relation-oids (append (mapcar #'pg-class-oid views) (mapcar #'pg-index-oid indexes)
                                    (mapcar #'pg-index-oid dependent-indexes)))
             (local (table-expression-dependency
                     table (lambda (expression)
                             (cascade-expression-matches-p expression routine-oids relation-oids))
                     nil)))
        (dolist (entry remote)
          (unless (transaction-held-relation-lock-p (pg-class-relfilenode (first entry)) *backend*)
            (ereport "40001" "column cascade dependencies changed while acquiring relation locks")))
        (stage-stored-regclass-cascade transaction routines views remote dependent-indexes)
        (if local (remove-dependent-table-expressions table (second local) (third local)) table)))))

(defun ensure-current-cascade-routines (routines)
  "Revalidate the planned routine descriptors while holding the write and catalog locks."
  (dolist (routine routines)
    (unless (eq routine (visible-stored-routine (pg-routine-signature routine)))
      (ereport "40001" "function ~s changed during cascade planning" (pg-routine-name routine)))))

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
