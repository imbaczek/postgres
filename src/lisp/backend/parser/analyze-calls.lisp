;;;; Bind stored and native scalar calls, preserving prepared and view identities.

(in-package #:pg)

(defun check-named-variadic-slot (name layout variadic arguments argument-names procedure-p)
  "Check the selected candidate, since a slot mismatch cannot expose a losing overload."
  (when variadic
    (let ((last (1- (length layout))))
      (unless (= (aref layout last) last)
        (report-named-variadic-placement name (call-signature arguments argument-names) procedure-p)))))

(defun check-stored-routine-call-kind (routine procedure-p qualified-name arguments argument-names)
  "Check the selected routine's kind before coercing arguments or rejecting decorations."
  (unless (eq (pg-routine-procedure-p routine) procedure-p)
    (let ((signature (format nil "~a(~a)" qualified-name (call-signature arguments argument-names))))
      (if (pg-routine-procedure-p routine)
          (ereport "42809" "~a is a procedure" signature :hint "To call a procedure, use CALL.")
          (ereport "42809" "~a is not a procedure" signature :hint "To call a function, use SELECT.")))))

(defun analyze-stored-routine-call (name raw table candidates decorations &optional (analyzed nil analyzed-p))
  (when (eq *persistent-expression-context* :untracked)
    (ereport "0A000" "stored routine calls in persistent expressions require dependency tracking"))
  (let ((layouts (loop for routine in candidates
                       for layout = (stored-routine-argument-layout routine raw (getf decorations :variadic))
                       when layout collect (cons routine layout))))
    (multiple-value-bind (arguments names unresolved)
        (if analyzed-p (values analyzed) (analyze-catalog-call-inputs raw table :defer-untyped-p t))
      (let* ((procedure-p (getf decorations :procedure-call))
             (qualified-name (if (getf decorations :schema)
                                 (format nil "~a.~a" (getf decorations :schema) name)
                                 name))
             (argument-names (when (or names (find :named-arg raw :key #'first))
                               (loop for operand in raw
                                     collect (when (eq (first operand) :named-arg) (second operand)))))
             (viable (remove-if-not (lambda (entry)
                                      (stored-routine-input-match-p (car entry) arguments (cdr entry)))
                                    layouts))
             (visible (if (or (and procedure-p (null (getf decorations :schema)))
                              (and (rest viable)
                                   (some (lambda (entry) (pg-routine-variadic-element-type (car entry)))
                                         viable)))
                          (visible-routine-signatures
                           viable #'stored-routine-call-input-types #'car (getf decorations :schema)
                           (lambda (entry) (find-if #'minusp (cdr entry))))
                          viable))
             (ranked (rank-routine-input-candidates visible arguments
                                                    #'stored-routine-call-input-types (constantly nil)))
             (selected (select-ranked-callable qualified-name ranked arguments argument-names procedure-p))
             (routine (car selected))
             (types (pg-routine-argument-types routine))
             (supplied (make-array (length types) :initial-element nil)))
        (check-named-variadic-slot qualified-name (cdr selected) (getf decorations :variadic)
                                   arguments argument-names procedure-p)
        (check-stored-routine-call-kind routine procedure-p qualified-name arguments argument-names)
        (when decorations
          (reject-scalar-call-aggregate-decorations (list* :func name raw decorations)))
        (let ((tail nil))
          (loop for argument in arguments for slot across (cdr selected)
                for parameter = (pop unresolved)
                for type = (stored-routine-slot-input-type routine slot)
                for value = (if parameter (resolve-deferred-query-parameter parameter type table) argument)
                do (if (minusp slot)
                       (push (coerce-common-expression value type) tail)
                       (setf (svref supplied slot) value)))
          (when tail
            (let* ((elements (nreverse tail))
                   (array (list :array elements :type (car (last types)) :typmod -1)))
              (setf (svref supplied (1- (length supplied)))
                    (inherit-expression-collation array elements)))))
        (let* ((persistent-p (member *persistent-expression-context*
                                     '(:routine-default :table-expression :view)))
               (defer-defaults-p (member *persistent-expression-context*
                                         '(:routine-default :table-expression)))
               (inputs (loop for type in types for slot from 0
                             for argument = (or (svref supplied slot)
                                                (unless defer-defaults-p
                                                  (analyze-routine-argument-default
                                                   (nth slot (pg-routine-argument-defaults routine)))))
                             collect (and argument (coerce-common-expression argument type)))))
          (when (pg-routine-returns-set-p routine)
            (when (eq *persistent-expression-context* :routine-default)
              (ereport "0A000" "set-returning functions are not allowed in function defaults"))
            (check-record-set-call-context))
          (let ((call (list (if (pg-routine-returns-set-p routine) :set-func :func)
                            name inputs :type (pg-routine-result-type routine) :typmod -1
                            :routine-signature (pg-routine-signature routine)
                            :routine-oid (pg-routine-oid routine)
                            :fields (routine-result-fields routine))))
            (when (pg-routine-result-row-type-oid routine)
              (setf (getf (cdddr call) :row-type-oid) (pg-routine-result-row-type-oid routine)))
            (when (pg-routine-variadic-element-type routine)
              (setf (getf (cdddr call) :variadic) t))
            (when (eq (first call) :set-func)
              (setf (getf (cdddr call) :routine-cost) (pg-routine-effective-cost routine)
                    (getf (cdddr call) :routine-rows) (pg-routine-effective-rows routine)))
            (when persistent-p
              (when (eq *persistent-expression-context* :view)
                (let ((omitted (loop for argument across supplied for slot from 0
                                     unless argument collect slot)))
                  (when omitted
                    (setf (getf (cdddr call) :routine-omitted-arguments) omitted))))
              (when (and defer-defaults-p (member nil inputs))
                (setf (getf (cdddr call) :deferred-routine-defaults) t))
              (let ((names (loop for input in raw for slot across (cdr selected)
                                 when (eq (first input) :named-arg)
                                   collect (cons slot (second input)))))
                (when names
                  (setf (getf (cdddr call) :routine-named-arguments) names))))
            ;; The caller's collation comes from supplied arguments. As in
            ;; parse_func.c, omitted defaults do not contribute to it.
            (multiple-value-bind (oid explicit-p)
                (merge-expression-collations
                 (loop for input in inputs for provided across supplied
                       when provided collect input))
              (when (and oid (plusp oid))
                (nconc call (list :routine-input-collation oid)))
              (bind-bootstrap-routine-execution
               (annotate-expression-collation call oid explicit-p) routine))))))))

(defun report-call-to-function (name schema arguments argument-names)
  (ereport "42809" "~@[~a.~]~a(~a) is not a procedure"
           schema name (call-signature arguments argument-names)
           :hint "To call a function, use SELECT."))

(defun rank-mixed-positional-routines (name raw table candidates builtins options &optional defer-native-p before-lookup force-native-ranking-p)
  "Resolve ordinary positional calls before assigning types to untyped operands."
  (let* ((procedure-p (getf options :procedure-call))
         (unresolved (mapcar #'untyped-query-parameter-occurrence-p raw))
         (unresolved-p (some #'identity unresolved))
         (arguments (mapcar (lambda (input unknown-p)
                              (if unknown-p
                                  (progn (resolve-deferred-parameter-collation input)
                                         (list :const +null+ :type :text))
                                  (analyze-expr input table)))
                            raw unresolved)))
    (when before-lookup (funcall before-lookup))
    (multiple-value-bind (ranked ranking-p)
        (rank-positional-callable-candidates raw arguments candidates builtins
                                             (or force-native-ranking-p procedure-p unresolved-p)
                                             (getf options :variadic))
      (when ranking-p
        (when (and (not procedure-p) ranked (or defer-native-p (not unresolved-p))
                   (every #'scalar-builtin-p ranked))
          (return-from rank-mixed-positional-routines (values nil arguments ranked unresolved)))
        (let* ((schema (getf options :schema))
               (qualified-name (if schema (format nil "~a.~a" schema name) name))
               (selected (select-ranked-callable qualified-name ranked arguments nil procedure-p))
               (stored-p (pg-routine-p selected)))
          (when (and procedure-p (not stored-p))
            (report-call-to-function name schema arguments nil))
          (when (and (not stored-p) (getf options :variadic)
                     (scalar-builtin-variadic-analyzer selected)
                     (eq (car (last (scalar-builtin-argument-types selected))) :any)
                     (car (last unresolved)))
            (ereport "42804" "VARIADIC argument must be an array"))
          (when stored-p
            (check-stored-routine-call-kind selected procedure-p qualified-name arguments nil)
            (when options
              (reject-scalar-call-aggregate-decorations (list* :func name raw options))))
          (when unresolved-p
            (when (and (not stored-p)
                       (eq (scalar-builtin-implicit-arguments-p selected) :array-comparison))
              (reject-scalar-call-aggregate-decorations (list* :func name raw options)))
            (setf arguments
                  (loop for input in raw for unknown-p in unresolved for argument in arguments
                        for type in (positional-routine-parameter-types selected arguments (getf options :variadic))
                        collect (if unknown-p
                                    (resolve-deferred-query-parameter input type table
                                                                      (unless stored-p name))
                                    argument))))
          (when stored-p
            (return-from rank-mixed-positional-routines
              (analyze-stored-routine-call name raw table (list selected) options arguments)))
          (setf builtins (list selected)))))
    (values nil arguments builtins unresolved)))

(defun native-named-routine-signature (builtin)
  (or (scalar-builtin-named-parameters (list builtin))
      (native-catalog-named-signature builtin)
      (when (and (string= (scalar-builtin-name builtin) "random")
                 (scalar-builtin-argument-types builtin))
        (mapcar (lambda (name type) (list name type :required))
                '("min" "max") (scalar-builtin-argument-types builtin)))))

(defun named-routine-input-types (candidate)
  (destructuring-bind (routine layout signature) candidate
    (declare (ignore signature))
    (let ((types (mixed-routine-input-types routine)))
      (loop for slot across layout
            collect (if (pg-routine-p routine)
                        (stored-routine-slot-input-type routine slot)
                        (nth slot types))))))

(defun visible-named-routine-candidates (candidates &optional schema)
  "Prefer the earliest schema for each projected input signature."
  (visible-routine-signatures candidates #'named-routine-input-types #'first schema
                              (lambda (candidate) (find-if #'minusp (second candidate)))))

(defun stored-named-routine-candidate (routine raw &optional explicit-variadic-p)
  "Project a stored signature into the caller's named-argument layout."
  (let ((layout (stored-routine-argument-layout routine raw explicit-variadic-p)))
    (when layout (list routine layout nil))))

(defun native-named-routine-candidate (builtin raw)
  "Project a native signature into the caller's named-argument layout."
  (let* ((signature (native-named-routine-signature builtin))
         (layout (and signature
                      (routine-argument-layout
                       raw (length signature)
                       (lambda (name) (position name signature :key #'first :test #'equal))
                       (lambda (slot) (not (eq (third (nth slot signature)) :required)))))))
    (when layout (list builtin layout signature))))

(defun rank-named-routine-inputs (candidates arguments &optional schema)
  "Rank named candidates against analyzed arguments in caller order."
  (let* ((visible (visible-named-routine-candidates candidates schema))
         (viable (remove-if-not
                  (lambda (candidate)
                    (loop for argument in arguments for type in (named-routine-input-types candidate)
                          always (or (in-unknown-constant-p argument)
                                     (sql-implicit-coercion-p (expr-type argument) type))))
                  visible)))
    (rank-routine-input-candidates viable arguments #'named-routine-input-types (constantly nil))))

(defun rank-mixed-named-routines (name raw table stored-routines native options &key aggregate-p before-lookup)
  "Resolve stored and native routines after mapping operands to formal slots.
The mapping also projects positional calls that omit trailing defaults."
  (let ((procedure-p (getf options :procedure-call))
        (stored (loop for routine in stored-routines
                      for candidate = (stored-named-routine-candidate routine raw (getf options :variadic))
                      when candidate collect candidate)))
    (when (or stored aggregate-p procedure-p)
      (let ((native (loop for builtin in native
                          for candidate = (native-named-routine-candidate builtin raw)
                          when candidate collect candidate)))
        (unless (or native before-lookup (and procedure-p (null stored)))
          (return-from rank-mixed-named-routines
            (analyze-stored-routine-call name raw table (mapcar #'first stored) options)))
        (multiple-value-bind (arguments names unresolved)
            (analyze-catalog-call-inputs raw table :defer-untyped-p t :before-named-validation before-lookup)
          (let* ((ranked (rank-named-routine-inputs (append native stored) arguments (getf options :schema)))
                 (argument-names (when names
                                   (loop for operand in raw
                                         collect (when (eq (first operand) :named-arg) (second operand)))))
                 (schema (getf options :schema))
                 (qualified-name (if schema (format nil "~a.~a" schema name) name))
                 (missing-hint
                   (when (and procedure-p names (not (getf options :variadic))
                              (null native) (null stored)
                              (some (lambda (routine)
                                      (and (pg-routine-variadic-element-type routine)
                                           (stored-routine-argument-layout routine raw t)))
                                    stored-routines))
                     "This call would be correct if the variadic array were labeled VARIADIC and placed last."))
                 (selected (select-ranked-callable qualified-name ranked arguments argument-names
                                                   procedure-p missing-hint)))
            (destructuring-bind (routine layout signature) selected
              (check-named-variadic-slot qualified-name layout (getf options :variadic)
                                         arguments argument-names procedure-p)
              (when (and procedure-p (not (pg-routine-p routine)))
                (report-call-to-function name schema arguments argument-names))
              (when (pg-routine-p routine)
                (check-stored-routine-call-kind routine procedure-p qualified-name arguments argument-names)
                (when options
                  (reject-scalar-call-aggregate-decorations (list* :func name raw options))))
              (let ((resolved
                      (loop for argument in arguments for parameter in unresolved
                            for type in (named-routine-input-types selected)
                            collect (if parameter (resolve-deferred-query-parameter parameter type table)
                                        argument))))
                (if (pg-routine-p routine)
                    (analyze-stored-routine-call name raw table (list routine) options resolved)
                    (let ((slots (make-array (length signature))))
                      (loop for (parameter type default) in signature for slot from 0
                            do (setf (svref slots slot) (list :const default :type type :typmod -1)))
                      (loop for argument in resolved for slot across layout
                            do (setf (svref slots slot)
                                     (coerce-common-expression argument (second (nth slot signature)))))
                      (values nil (coerce slots 'list) routine
                              (when aggregate-p
                                (loop for operand in raw for slot across layout
                                      collect (cons slot (when (eq (first operand) :named-arg)
                                                           (second operand))))))))))))))))

(defun ranking-window-kind-for-name (canonical-name)
  "Identify the execution family of a window function by its canonical name."
  (cdr (assoc canonical-name
              '(("row_number" . :row-number) ("rank" . :rank) ("dense_rank" . :dense-rank)
                ("percent_rank" . :percent-rank) ("cume_dist" . :cume-dist)
                ("ntile" . :ntile) ("lead" . :lead) ("lag" . :lag)
                ("first_value" . :first-value) ("last_value" . :last-value) ("nth_value" . :nth-value))
              :test #'equal)))

(defun raw-ranking-window-kind (expr)
  "Recognize native ranking and value-window functions in the visible namespace."
  (when (eq (first expr) :func)
    (let ((kind (ranking-window-kind-for-name (second expr))))
      (when (and kind (native-aggregate-window-name-visible-p expr #\w)) kind))))

(defun analyze-type-cast-call (expression table binding builtins target restricted-p)
  "Use functional type coercion after exact signatures and before implicit resolution."
  (let* ((name (second expression))
         (arguments (third expression))
         (options (cdddr expression))
         (schema (getf options :schema))
         (raw (first arguments)))
    (when (and (= (length arguments) 1)
               (not (native-scalar-call-binding-p binding))
               (not (eq (first raw) :named-arg))
               (or (null schema) (equal schema "pg_catalog"))
               (not (or (getf options :variadic) (getf options :call-distinct)
                        (getf options :call-order))))
      (let* ((input (analyze-common-type-input raw table t))
             (source (and input (expr-type input))))
        (cond
          ((some (lambda (builtin)
                   (equal (scalar-builtin-argument-types builtin) (list source)))
                 builtins)
           nil)
          ((or (and (member target '(:text :varchar :name)) (null input))
               (in-unknown-constant-p input))
           (reject-scalar-call-aggregate-decorations expression)
           (analyze-cast-expression (list :cast raw target -1) table))
          ((and (not (eq source :record)) (sql-cast-allowed-p source target)
                (or (member target '(:text :varchar :name)) (eq source target)
                    (member source '(:text :varchar :name))
                    (loop for (nil from to nil nil method) in +sql-builtin-casts+
                            thereis (and (eq from source) (eq to target) (char= method #\b))))
                (not (and (not restricted-p) (null binding)
                          (find source (stored-routine-candidates name schema 1)
                                :key (lambda (routine) (first (pg-routine-argument-types routine)))))))
           (reject-scalar-call-aggregate-decorations expression)
           (if (and (eq source target) (plpgsql-call-destination input))
               input
               (inherit-expression-collation
                (list :cast input :type target :typmod -1) (list input)))))))))

(defparameter +functional-type-cast-targets+
  (append '(("text" . :text) ("bool" . :bool) ("int2" . :int2)
            ("int4" . :int4) ("int8" . :int8) ("oid" . :oid) ("numeric" . :numeric)
            ("float4" . :float4) ("float8" . :float8)
            ("date" . :date) ("time" . :time) ("timetz" . :timetz)
            ("timestamp" . :timestamp) ("timestamptz" . :timestamptz)
            ("interval" . :interval) ("oid8" . :oid8) ("pg_lsn" . :pg-lsn)
            ("varchar" . :varchar) ("name" . :name) ("bit" . :bit) ("varbit" . :varbit)
            ("bytea" . :bytea) ("uuid" . :uuid) ("aclitem" . :aclitem))
          (loop for (type) in +sql-expression-types+
                when (pg.sql-types::sql-oid-alias-type-p type)
                  collect (cons (sql-type-catalog-name type) type)))
  "Catalog type names admitted as functional casts.")

(defun select-mixed-native-implementation (name raw builtins arguments schema variadic)
  "Select the implementation before applying a family-specific analyzer.
A rename can put fixed and variadic signatures from different families under one SQL name."
  (let* ((signatures (positional-native-overload-signatures builtins (length raw) variadic))
         (effective (mapcar #'car signatures)))
    (multiple-value-bind (stored native)
        (visible-positional-routine-overloads nil effective (length raw) schema variadic)
      (declare (ignore stored))
      (let* ((ranked (rank-positional-callable-candidates raw arguments nil native t variadic))
             (qualified (if schema (format nil "~a.~a" schema name) name))
             (selected (select-ranked-callable qualified ranked arguments)))
        (cdr (assoc selected signatures))))))

(defun analyze-selected-native-call (expr table schema builtins arguments arguments-p)
  "Analyze the operands and dispatch a call that found no stored winner."
  (let* ((options (cdddr expr))
         (raw-name (second expr))
         (alias-p (some (lambda (item) (not (equal raw-name (scalar-builtin-name item)))) builtins))
         (name (if alias-p raw-name
                   (builtin-function-name raw-name (and (equal schema "pg_catalog") schema))))
         (raw (third expr))
         (decorated-p (or (getf options :call-distinct) (getf options :call-order)))
         (variadic (getf options :variadic))
         (mixed-p (and alias-p
                       (some (lambda (item)
                               (not (equal (scalar-builtin-name item)
                                           (scalar-builtin-name (first builtins)))))
                             (rest builtins)))))
    (multiple-value-bind (args random-signature named-selection)
        (cond
          (arguments-p arguments)
          ((and mixed-p (find :named-arg raw :key #'first))
           (multiple-value-bind (stored inputs selected)
               (rank-mixed-named-routines name raw table nil builtins (list* :schema schema options)
                                          :aggregate-p t)
             (declare (ignore stored))
             (values inputs nil selected)))
          (t
           (multiple-value-bind (inputs signature)
               (analyze-call-argument-list name raw table variadic schema builtins)
             (values inputs signature))))
      (when (and (null builtins) (member name '("row_number" "rank" "dense_rank") :test #'string=)
                 (native-aggregate-window-name-visible-p expr #\w))
        (when args (ereport "42883" "function ~a with these arguments does not exist" name))
        (ereport "42809" "window function ~a requires an OVER clause" name))
      (let* ((builtins
               (cond
                 (named-selection (list named-selection))
                 (mixed-p (list (select-mixed-native-implementation name raw builtins args schema variadic)))
                 (t builtins)))
             (variadic-builtin (find-if #'scalar-builtin-variadic-analyzer builtins))
             (prepare-call (when variadic-builtin (scalar-builtin-variadic-analyzer variadic-builtin))))
        (cond
          (prepare-call
           (funcall prepare-call (scalar-builtin-name variadic-builtin) builtins args variadic))
          ((numeric-function-p name builtins)
           ;; Select the signature before rejecting decorations and coercing constants.
           (let ((*defer-function-constant-coercion-p* decorated-p))
             (analyze-numeric-function name builtins args schema random-signature)))
          ((and builtins (not (eq (scalar-builtin-implicit-arguments-p (first builtins)) :syntax-only)))
           (handler-case (analyze-scalar-builtin name builtins args decorated-p expr)
             (pg-error (condition)
               (if (and (getf options :schema)
                        (string= (pg-error-sqlstate condition) "42883"))
                   (ereport "42883" "function ~a.~a(~a) does not exist"
                            schema name (call-signature args))
                   (error condition)))))
          (t (ereport "42883" "function ~a(~a) does not exist" name (call-signature args))))))))

(defun resolve-filtered-scalar-before-coercion (expr arguments builtins)
  "Rank scalars before FILTER inference or explicit variadic operand validation can affect lookup."
  (let* ((options (cdddr expr))
         (schema (getf options :schema))
         (name (second expr))
         (raw (third expr))
         (argument-names (mapcar (lambda (input)
                                   (when (eq (first input) :named-arg) (second input)))
                                 raw)))
    (when (and (getf options :call-filter)
               (or (some (lambda (builtin)
                           (member :variadic-any (scalar-builtin-argument-types builtin)))
                         builtins)
                   (loop for input in raw for argument in arguments
                         for operand = (if (eq (first input) :named-arg) (third input) input)
                         for parameter = (query-parameter-under-collation operand)
                           thereis (and parameter (in-unknown-constant-p argument)
                                        (not (untyped-query-parameter-p parameter))))))
      (let* ((qualified-name (if schema (format nil "~a.~a" schema name) name))
             (stored (stored-routine-candidates name schema (length raw)))
             (ranked
               (if (some #'identity argument-names)
                   (mapcar #'first
                           (rank-named-routine-inputs
                            (append (loop for routine in stored
                                          for candidate = (stored-named-routine-candidate routine raw (getf options :variadic))
                                          when candidate collect candidate)
                                    (loop for builtin in builtins
                                          for candidate = (native-named-routine-candidate builtin raw)
                                          when candidate collect candidate))
                            arguments schema))
                   (multiple-value-bind (visible-stored visible-native)
                       (visible-positional-routine-overloads
                        stored (mapcar #'car (positional-native-overload-signatures
                                              builtins (length raw) (getf options :variadic)))
                        (length raw) schema (getf options :variadic))
                     (rank-positional-callable-candidates
                      raw arguments visible-stored visible-native t (getf options :variadic)))))
             (selected (select-ranked-callable qualified-name ranked arguments argument-names)))
        (when (pg-routine-p selected)
          (check-stored-routine-call-kind selected nil qualified-name arguments argument-names))
        (reject-scalar-call-aggregate-decorations expr)))))

(defun scalar-call-candidates (name schema arity named-p binding restricted-p)
  "Collect candidates from the visible catalog or the saved native call identity."
  (let* ((signature-p (native-scalar-call-binding-p binding))
         (binding-name (if signature-p (native-scalar-binding-name binding name) name))
         (fresh-p (not (or binding restricted-p))))
    (flet ((candidates-in (table)
             (if fresh-p (visible-native-scalar-family name table)
                 (gethash binding-name table))))
      (let ((candidates (candidates-in *scalar-builtin-descriptors*)))
        (unless named-p
          (dolist (candidate (candidates-in *native-default-call-candidates*))
            (when (= arity (length (scalar-builtin-argument-types candidate)))
              (push candidate candidates))))
        (cond (signature-p
               (native-scalar-binding-candidates name candidates
                                                 (native-scalar-binding-signature binding)))
              (restricted-p (when (equal schema "pg_catalog") candidates))
              (fresh-p (visible-native-call-candidates candidates schema))
              (t candidates))))))

(defun analyze-function-expression (expr table &optional native-binding lookup-arguments)
  "Resolve a supported scalar or administrative function call."
  (let* ((name (second expr))
         (raw (third expr))
         (options (cdddr expr))
         ;; The restricted SQL checker admits native names before analysis.
         ;; Bind unqualified calls to that namespace regardless of search_path.
         (restricted-p (and *backend* (backend-startup-user *backend*)
                            (rewind-restricted-sql-session-p)))
         (schema (or (getf options :schema) (and restricted-p "pg_catalog")))
         (arity (length raw))
         (named-p (some (lambda (input) (eq (first input) :named-arg)) raw))
         (builtins (scalar-call-candidates name schema arity named-p native-binding restricted-p))
         (arguments nil)
         (arguments-p nil))
    (when (getf options :minmax-syntax-p)
      (when (or (null raw) named-p (getf options :variadic)
                (getf options :call-distinct) (getf options :call-order))
        (ereport "42601" "invalid GREATEST or LEAST syntax"))
      (return-from analyze-function-expression
        (analyze-minmax-function name raw table)))
    (let ((window-kind (raw-ranking-window-kind expr)))
      (when (and window-kind
                 (case window-kind
                   (:ntile (= arity 1))
                   ((:lead :lag) (<= 1 arity 3))
                   ((:first-value :last-value) (= arity 1))
                   (:nth-value (= arity 2))
                   (otherwise (zerop arity))))
        (let ((stored (unless native-binding
                        (analyze-competing-stored-aggregate-name expr table))))
          (when stored (return-from analyze-function-expression stored))
          (when (member window-kind '(:ntile :lead :lag :first-value :last-value :nth-value))
            (validate-native-window-signature expr table :require-over t))
          (ereport "42809" "window function ~a requires an OVER clause" name))))
    (when (and lookup-arguments (not (or native-binding restricted-p))
               (or builtins (null schema) (sql-namespace-oid schema)))
      (resolve-filtered-scalar-before-coercion expr lookup-arguments builtins))
    (let ((target (cdr (assoc name +functional-type-cast-targets+ :test #'string=))))
      (when target
        (let ((cast (analyze-type-cast-call expr table native-binding builtins target restricted-p)))
          (when cast (return-from analyze-function-expression cast)))))
    (unless (or native-binding restricted-p)
      (let ((candidates (stored-routine-candidates name schema arity)))
        (when candidates
          (cond
            ((not (some (lambda (builtin)
                          (or (scalar-builtin-variadic-analyzer builtin)
                              (and named-p (native-named-routine-signature builtin))
                              (scalar-builtin-named-parameters (list builtin))
                              (= arity (length (scalar-builtin-argument-types builtin)))))
                        builtins))
             (return-from analyze-function-expression
               (if lookup-arguments
                   (analyze-stored-routine-call name raw table candidates options lookup-arguments)
                   (analyze-stored-routine-call name raw table candidates options))))
            ((or named-p (scalar-builtin-named-parameters builtins))
             (multiple-value-bind (stored analyzed builtin)
                 (rank-mixed-named-routines name raw table candidates builtins options)
               (when stored (return-from analyze-function-expression stored))
               (when builtin
                 (setf builtins (list builtin) arguments analyzed arguments-p t))))
            ((not (scalar-builtin-call-policy-p builtins '(:syntax-only)))
             (let* ((variadic-p (some #'scalar-builtin-variadic-analyzer builtins))
                    (signatures (when variadic-p
                                  (positional-native-overload-signatures
                                   builtins arity (getf options :variadic)))))
               (when (or (not variadic-p)
                         (some (lambda (builtin)
                                 (or (scalar-builtin-catalog-variadic-element-type builtin)
                                     (member :variadic-any (scalar-builtin-argument-types builtin))))
                               builtins))
                 (multiple-value-bind (visible-stored visible-native)
                     (visible-positional-routine-overloads
                      candidates (if variadic-p (mapcar #'car signatures) builtins)
                      arity schema (getf options :variadic))
                   (multiple-value-bind (stored analyzed ranked-native)
                       (rank-mixed-positional-routines name raw table visible-stored visible-native options)
                     (when stored (return-from analyze-function-expression stored))
                     (setf builtins (if variadic-p
                                        (mapcar (lambda (signature) (cdr (assoc signature signatures)))
                                                ranked-native)
                                        ranked-native)
                           arguments analyzed arguments-p t))))))))))
    (when (and (not arguments-p) (not named-p)
               (some #'scalar-builtin-catalog-variadic-element-type builtins)
               (some #'untyped-query-parameter-occurrence-p raw))
      (let ((signatures (positional-native-overload-signatures
                         builtins arity (getf options :variadic))))
        (multiple-value-bind (stored analyzed ranked-native)
            (rank-mixed-positional-routines name raw table nil (mapcar #'car signatures) options)
          (declare (ignore stored))
          (setf builtins (mapcar (lambda (signature) (cdr (assoc signature signatures))) ranked-native)
                arguments analyzed arguments-p t))))
    (when (and (not arguments-p) (not named-p)
               (some (lambda (builtin)
                       (and (= arity (length (scalar-builtin-argument-types builtin)))
                            (not (scalar-builtin-variadic-analyzer builtin))))
                     builtins)
               (not (scalar-builtin-named-parameters builtins))
               (not (scalar-builtin-call-policy-p builtins '(:random :syntax-only)))
               (some #'untyped-query-parameter-occurrence-p raw))
      (multiple-value-bind (stored analyzed ranked-native)
          (rank-mixed-positional-routines name raw table nil builtins options)
        (declare (ignore stored))
        (setf builtins ranked-native arguments analyzed arguments-p t)))
    (when (and schema (null builtins))
      (report-qualified-routine-lookup-failure name schema raw table
                                               (getf options :call-order) lookup-arguments))
    (analyze-selected-native-call expr table schema builtins arguments arguments-p)))

(defun prepare-bootstrap-call-binding (expr binding)
  "Keep Parse's bootstrap OID while resolving its definition for the first executable plan."
  (let ((oid (cond ((pg-routine-p binding) (pg-routine-oid binding))
                   ((native-scalar-call-binding-p binding)
                    (third (native-procedure-entry (native-scalar-binding-name binding (second expr))
                                                   (native-scalar-binding-signature binding)))))))
    (when oid
      (multiple-value-bind (native metadata) (sql-native-procedure-by-oid oid)
        (when native
          (or (sql-stored-routine-by-oid oid)
              (when (pg-routine-p binding)
                (let ((name (first metadata)) (types (second metadata)))
                  (if (equal name (second expr))
                      (cons :native-scalar types)
                      (list* :native-scalar name types))))))))))

(defun analyze-prepared-function-expression (expr table &optional lookup-arguments)
  "Reuse the Parse winner for this raw call site, with freshly analyzed operands."
  (let* ((state *prepared-routine-bindings*)
         (calls (prepared-routine-bindings-calls state))
         (binding (and calls (gethash expr calls))))
    (when (and *admitting-prepared-bootstrap-plans-p*
               (not (prepared-routine-bindings-bootstrap-planned-p state)))
      (let ((planned (prepare-bootstrap-call-binding expr binding)))
        (when planned
          (setf binding planned)
          (record-prepared-routine-selection expr planned))))
    (if (pg-routine-p binding)
        (analyze-stored-routine-call (second expr) (third expr) table
                                     (list binding) (cdddr expr))
        (let ((result (analyze-function-expression expr table binding lookup-arguments)))
          (unless binding
            (let* ((properties (when (member (first result) '(:func :set-func :single-record))
                                 (cdddr result)))
                   (signature (getf properties :routine-signature))
                   (winner (if signature (visible-prepared-stored-routine signature)
                               (analyzed-native-call-binding expr result properties))))
              (record-prepared-routine-selection expr winner)))
          result))))

(defun effective-view-scalar-binding (expr saved)
  "Use the view's OID, retaining any bootstrap binding admitted by this prepared SELECT."
  (let* ((routine (when (and (consp saved) (integerp (car saved)))
                    (or (sql-stored-routine-by-oid (car saved))
                        (ereport "42883" "view references missing function with OID ~d" (car saved)))))
         (bootstrap-p (or (native-scalar-call-binding-p saved)
                          (and routine (sql-native-procedure-by-oid (pg-routine-oid routine)))))
         (state *prepared-routine-bindings*)
         (calls (and state (prepared-routine-bindings-calls state)))
         (admitted (and bootstrap-p calls (not *rendering-bound-view-p*)
                        (prepared-routine-bindings-bootstrap-planned-p state)
                        (gethash expr calls))))
    (or admitted
        (when (native-scalar-call-binding-p saved)
          (prepare-bootstrap-call-binding expr saved))
        routine
        saved)))

(defun analyze-scalar-call-site (expr table &optional lookup-arguments)
  "Analyze a bound view call or select and record an ordinary call's identity."
  (let* ((options (cdddr expr))
         (binding (view-call-site-binding expr))
         (selected (when binding (effective-view-scalar-binding expr binding)))
         (result
           (cond
             ((pg-routine-p selected)
              (record-prepared-routine-selection expr selected)
              (analyze-stored-routine-call (pg-routine-name selected) (third expr)
                                           table (list selected) options))
             ((native-call-binding-p selected)
              (record-prepared-routine-selection expr selected)
              (analyze-function-expression expr table selected lookup-arguments))
             (*prepared-routine-bindings* (analyze-prepared-function-expression expr table lookup-arguments))
             (t (analyze-function-expression expr table nil lookup-arguments)))))
    ;; Deparse prints defaults that were materialized by analysis.
    (when (and *rendering-bound-view-p*
               (native-call-binding-p selected)
               (member (first result) '(:func :set-func :single-record))
               (or (stored-routine-candidates (second expr) nil (length (third expr)))
                   (and (/= (length (third expr)) (length (third result)))
                        (stored-routine-candidates (second expr) nil (length (third result))))))
      (setf (getf (cdddr result) :qualified-native-call) t))
    (when (and *view-routine-bindings* (null binding))
      (let* ((properties (when (member (first result) '(:func :set-func :single-record))
                           (cdddr result)))
             (oid (getf properties :routine-oid)))
        (record-view-call-site-binding
         expr (if oid (cons oid (getf properties :routine-signature))
                  (analyzed-native-call-binding expr result properties))
         properties)))
    result))

(defun rank-aggregate-name-overloads (expr scope stored)
  "Rank stored scalar and native aggregate signatures visible to the call."
  (let* ((name (second expr))
         (raw (third expr))
         (binding (native-aggregate-window-binding expr))
         (options (if (and (consp binding) (eq (first binding) :native-aggregate-window))
                      (list* :schema (sql-regnamespace-output
                                      (sql-native-routine-namespace-oid (second binding)))
                             (cdddr expr))
                      (cdddr expr)))
         (filter nil)
         (before-lookup (when (getf (cdddr expr) :call-filter)
                          (lambda () (setf filter (analyze-aggregate-filter expr scope)))))
         (native (visible-native-aggregate-window-candidates expr name (length raw))))
    (if (find :named-arg raw :key #'first)
        (multiple-value-bind (result arguments builtin argument-order)
            (rank-mixed-named-routines name raw scope stored native options
                                       :aggregate-p t :before-lookup before-lookup)
          (values result arguments builtin (make-list (length arguments)) argument-order filter))
        (multiple-value-bind (stored builtins)
            (visible-positional-routine-overloads stored native (length raw) (getf options :schema)
                                                  (getf options :variadic))
          (multiple-value-bind (result arguments ranked unresolved)
              (rank-mixed-positional-routines name raw scope stored builtins options t before-lookup)
            (values result arguments ranked unresolved nil filter))))))

(defun analyze-competing-stored-aggregate-name (expr scope)
  "Return the scalar expression when a stored overload wins an aggregate name."
  (let* ((name (second expr))
         (raw (third expr))
         (schema (getf (cdddr expr) :schema))
         (binding (native-aggregate-window-binding expr)))
    (cond
      ((and (native-call-binding-p binding) (find :named-arg raw :key #'first))
       (multiple-value-bind (result arguments builtin unresolved argument-order filter)
           (rank-aggregate-name-overloads expr scope nil)
         (declare (ignore result builtin))
         (values nil arguments unresolved argument-order filter)))
      ((native-call-binding-p binding) nil)
      (binding (analyze-scalar-call-site expr scope))
      (t
       (let ((candidates
               (unless (and *backend* (backend-startup-user *backend*)
                            (rewind-restricted-sql-session-p))
                 (stored-routine-candidates name schema (length raw)))))
         (multiple-value-bind (result arguments builtins unresolved argument-order filter)
             (when (or candidates (find :named-arg raw :key #'first))
               (rank-aggregate-name-overloads expr scope candidates))
           (declare (ignore builtins))
           (unless result
             (return-from analyze-competing-stored-aggregate-name
               (values nil arguments unresolved argument-order filter)))
           (reject-scalar-call-aggregate-decorations expr)
           (let* ((properties (cdddr result))
                  (oid (getf properties :routine-oid))
                  (signature (getf properties :routine-signature)))
             (record-view-call-site-binding expr (cons oid signature) properties)
             (record-prepared-routine-selection expr
                                                (find oid candidates :key #'pg-routine-oid))
             result)))))))
